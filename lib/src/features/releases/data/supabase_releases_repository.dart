import 'dart:async';
import 'dart:collection';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/data/supabase_watch.dart';
import '../../apps/domain/app_project.dart';
import '../domain/release.dart';
import 'releases_repository.dart';

/// `releases` + `release_steps`, kept up to date by the runner; `release_logs`
/// streams line by line.
class SupabaseReleasesRepository implements ReleasesRepository {
  SupabaseReleasesRepository(this._client);

  final SupabaseClient _client;
  final _writes = StreamController<void>.broadcast();

  /// Lists show a release's status, version and timing, never its steps,
  /// so those stay out: a running build touches its steps every few
  /// seconds, and each touch would re-send every release of the team.
  /// [watchRelease] carries the steps for the one screen that shows them.
  @override
  Stream<List<Release>> watchReleases() => watchQuery(
    client: _client,
    tables: const ['releases'],
    refresh: _writes.stream,
    fetch: () async {
      final rows = await _client
          .from('releases')
          .select()
          .order('created_at', ascending: false);
      return [for (final row in rows) _fromRow(row)];
    },
  );

  @override
  Stream<Release?> watchRelease(String releaseId) => watchQuery(
    client: _client,
    tables: const ['releases', 'release_steps'],
    refresh: _writes.stream,
    filterColumn: 'id',
    filterValue: releaseId,
    // Without this the steps were filtered by their own id, never matched,
    // and the timeline only moved when the release row itself changed.
    filterColumnOf: const {'release_steps': 'release_id'},
    fetch: () async {
      final row = await _client
          .from('releases')
          .select('*, release_steps(*)')
          .eq('id', releaseId)
          .maybeSingle();
      return row == null ? null : _fromRow(row);
    },
  );

  @override
  /// Loaded once, then one line at a time as the runner writes it, and
  /// handed out at most a few times a second. (Supabase's own `.stream()`
  /// re-sends the whole log on every line: thousands of full rebuilds
  /// during a build, which is what made this page crawl.)
  Stream<List<LogLine>> watchLog(String releaseId) {
    late final StreamController<List<LogLine>> controller;
    RealtimeChannel? channel;
    Timer? flush;
    var closed = false;
    // Keyed by seq, so a line that arrives live before the first load, or
    // out of order, still ends up in its place.
    final lines = SplayTreeMap<int, LogLine>();

    LogLine parse(Map<String, dynamic> row) => LogLine(
      at: DateTime.parse(row['at'] as String),
      text: row['text'] as String,
      stepId: row['step_id'] as String?,
      level: LogLevel.values.byName((row['level'] as String?) ?? 'info'),
    );
    void emit() {
      flush = null;
      if (!closed) controller.add(List.unmodifiable(lines.values));
    }

    void schedule() => flush ??= Timer(const Duration(milliseconds: 200), emit);
    Future<void> load() async {
      final rows = await _client
          .from('release_logs')
          .select()
          .eq('release_id', releaseId)
          .order('seq', ascending: true);
      for (final row in rows) {
        lines[row['seq'] as int] = parse(row);
      }
      if (!closed) emit();
    }

    controller = StreamController<List<LogLine>>(
      onListen: () {
        unawaited(load());
        channel =
            _client.channel(
              'log:$releaseId:${DateTime.now().microsecondsSinceEpoch}',
            )..onPostgresChanges(
              event: PostgresChangeEvent.insert,
              schema: 'public',
              table: 'release_logs',
              filter: PostgresChangeFilter(
                type: PostgresChangeFilterType.eq,
                column: 'release_id',
                value: releaseId,
              ),
              callback: (payload) {
                final row = payload.newRecord;
                lines[row['seq'] as int] = parse(row);
                schedule();
              },
            );
        // A (re)connection may have missed lines: load again, by seq.
        channel!.subscribe((status, _) {
          if (status == RealtimeSubscribeStatus.subscribed) unawaited(load());
        });
      },
      onCancel: () async {
        closed = true;
        flush?.cancel();
        final open = channel;
        channel = null;
        if (open != null) await _client.removeChannel(open);
      },
    );
    return controller.stream;
  }

  @override
  Future<Release> startRelease(Release release) async {
    try {
      await _insertRelease(release);
    } on PostgrestException catch (e) {
      if (e.message.contains('release_limit_reached')) {
        throw const ReleaseLimitReached();
      }
      if (e.message.contains('previews_not_enabled')) {
        throw const PreviewsNotEnabled();
      }
      rethrow;
    }
    // Mails the team that someone is releasing. Never holds up the release.
    unawaited(
      _client.functions
          .invoke('notify-release', body: {'release_id': release.id})
          .then<void>((_) {}, onError: (_) {}),
    );
    _touch();
    return release;
  }

  Future<void> _insertRelease(Release release) async {
    await _client.from('releases').insert({
      'id': release.id,
      'app_id': release.appId,
      'team_id': release.teamId,
      'number': release.number,
      'platform': release.platform.name,
      'track': release.track.name,
      'version_name': release.versionName,
      'build_number': release.buildNumber,
      'status': release.status.name,
      'branch': release.branch,
      'started_by_name': release.startedByName,
    });
    await _client.from('release_steps').insert([
      for (final step in release.steps)
        {
          'id': step.id,
          'release_id': release.id,
          'name': step.name,
          'position': step.order,
          'status': step.status.name,
        },
    ]);
  }

  @override
  Future<void> cancelRelease(String releaseId) async {
    // The runner notices the flag and stops; a queued release is simply
    // marked cancelled.
    await _client
        .from('releases')
        .update({'cancel_requested': true})
        .eq('id', releaseId);
    await _client
        .from('releases')
        .update({
          'status': ReleaseStatus.cancelled.name,
          'finished_at': DateTime.now().toUtc().toIso8601String(),
        })
        .eq('id', releaseId)
        .eq('status', ReleaseStatus.queued.name);
    _touch();
  }

  @override
  Future<void> removeFromQueue(List<String> releaseIds) async {
    if (releaseIds.isEmpty) return;
    final removed = await _client
        .from('releases')
        .update({
          'status': ReleaseStatus.cancelled.name,
          'finished_at': DateTime.now().toUtc().toIso8601String(),
          'error_message': 'Removed from the queue.',
        })
        .inFilter('id', releaseIds)
        .eq('status', ReleaseStatus.queued.name)
        .select('id');
    final ids = [for (final row in removed) row['id'] as String];
    if (ids.isNotEmpty) {
      await _client
          .from('release_steps')
          .update({'status': StepStatus.skipped.name})
          .inFilter('release_id', ids)
          .eq('status', StepStatus.pending.name);
    }
    _touch();
  }

  /// Runners heartbeat every 20 seconds; two minutes of silence counts as
  /// gone. Re-checked every 30 seconds on top of the realtime events, so a
  /// machine that simply stopped is noticed too.
  @override
  Stream<bool> watchRunnerOnline() {
    final ticks = Stream<void>.periodic(const Duration(seconds: 30));
    return watchQuery(
      client: _client,
      tables: const ['runners'],
      refresh: ticks,
      fetch: () async {
        final since = DateTime.now()
            .toUtc()
            .subtract(const Duration(minutes: 2))
            .toIso8601String();
        final rows = await _client
            .from('runners')
            .select('id')
            .gte('last_seen_at', since)
            .limit(1);
        return rows.isNotEmpty;
      },
    );
  }

  @override
  Future<QueueInfo?> queueInfo(String releaseId) async => QueueInfo.fromJson(
    await _client.rpc('release_queue', params: {'p_release': releaseId}),
  );

  /// Null until the release_limit migration is in; the console then shows
  /// no allowance instead of failing.
  @override
  Future<ReleaseUsage?> usage() async {
    try {
      return ReleaseUsage.fromJson(await _client.rpc('release_usage'));
    } on Object {
      return null;
    }
  }

  @override
  Future<void> deleteReleasesOfApp(String appId) async {
    // Cascades through release_steps and release_logs.
    await _client.from('releases').delete().eq('app_id', appId);
    _touch();
  }

  @override
  void dispose() {
    unawaited(_writes.close());
  }

  void _touch() {
    if (!_writes.isClosed) _writes.add(null);
  }

  static Release _fromRow(Map<String, dynamic> row) {
    DateTime? when(String key) =>
        row[key] == null ? null : DateTime.parse(row[key] as String);
    final steps = [
      for (final s in (row['release_steps'] as List? ?? const []))
        ReleaseStep(
          id: s['id'] as String,
          name: s['name'] as String,
          order: s['position'] as int,
          status: StepStatus.values.byName(s['status'] as String),
          startedAt: s['started_at'] == null
              ? null
              : DateTime.parse(s['started_at'] as String),
          finishedAt: s['finished_at'] == null
              ? null
              : DateTime.parse(s['finished_at'] as String),
        ),
    ]..sort((a, b) => a.order.compareTo(b.order));
    return Release(
      id: row['id'] as String,
      appId: row['app_id'] as String,
      teamId: row['team_id'] as String,
      number: row['number'] as int,
      platform: Platform.values.byName(row['platform'] as String),
      track: ReleaseTrack.parse(
        row['track'] as String?,
        Platform.values.byName(row['platform'] as String),
      ),
      versionName: row['version_name'] as String,
      buildNumber: row['build_number'] as int?,
      status: ReleaseStatus.values.byName(row['status'] as String),
      branch: row['branch'] as String,
      commit: (row['commit'] as String?) ?? '',
      startedByName: (row['started_by_name'] as String?) ?? '',
      createdAt: DateTime.parse(row['created_at'] as String),
      startedAt: when('started_at'),
      finishedAt: when('finished_at'),
      steps: steps,
      artifacts: [
        for (final a in (row['artifacts'] as List? ?? const [])) a as String,
      ],
      errorMessage: row['error_message'] as String?,
      previewUrl: row['preview_url'] as String?,
    );
  }
}

import 'dart:io';
import 'package:flutter/material.dart';
import 'package:hooplab/models/live_workout.dart';
import 'package:hooplab/models/session.dart';
import 'package:hooplab/services/live_workout_storage.dart';
import 'package:hooplab/services/session_storage.dart';
import 'package:hooplab/pages/live_workout_summary.dart';
import 'package:hooplab/pages/shot_log.dart';

class SessionHistoryPage extends StatefulWidget {
  const SessionHistoryPage({super.key});

  @override
  State<SessionHistoryPage> createState() => _SessionHistoryPageState();
}

class _SessionHistoryPageState extends State<SessionHistoryPage> {
  List<Session> _sessions = [];
  List<LiveWorkout> _workouts = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final sessions = await SessionStorage.loadAll();
    final workouts = await LiveWorkoutStorage.loadAll();
    if (mounted) {
      setState(() {
        _sessions = sessions;
        _workouts = workouts;
        _loading = false;
      });
    }
  }

  /// Sessions and live workouts, newest first, as one list to render.
  List<Object> get _entries {
    final entries = <Object>[..._sessions, ..._workouts];
    entries.sort((a, b) => _createdAt(b).compareTo(_createdAt(a)));
    return entries;
  }

  static DateTime _createdAt(Object entry) => entry is Session
      ? entry.createdAt
      : (entry as LiveWorkout).createdAt;

  Future<void> _delete(Session session) async {
    await SessionStorage.delete(session.id);
    setState(() => _sessions.removeWhere((s) => s.id == session.id));
  }

  Future<void> _deleteWorkout(LiveWorkout workout) async {
    await LiveWorkoutStorage.delete(workout.id);
    setState(() => _workouts.removeWhere((w) => w.id == workout.id));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Session History'),
        backgroundColor: Colors.transparent,
        foregroundColor: Theme.of(context).colorScheme.onSurface,
        elevation: 0,
        centerTitle: true,
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : (_sessions.isEmpty && _workouts.isEmpty)
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.history, size: 64, color: theme.colorScheme.onSurface.withValues(alpha: 0.3)),
                      const SizedBox(height: 16),
                      Text(
                        'No saved sessions yet',
                        style: theme.textTheme.titleMedium?.copyWith(
                          color: theme.colorScheme.onSurface.withValues(alpha: 0.5),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Analyze a video or run a live workout, then Save to keep it.',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurface.withValues(alpha: 0.4),
                        ),
                      ),
                    ],
                  ),
                )
              : Builder(
                  builder: (context) {
                    final entries = _entries;
                    return RefreshIndicator(
                      onRefresh: _load,
                      child: ListView.separated(
                        padding: const EdgeInsets.all(16),
                        itemCount: entries.length + 1,
                        separatorBuilder: (_, i) => i == 0 ? const SizedBox(height: 20) : const SizedBox(height: 12),
                        itemBuilder: (context, index) {
                          if (index == 0) {
                            return _StatsHeader(
                              sessions: _sessions,
                              workouts: _workouts,
                            );
                          }
                          final entry = entries[index - 1];
                          if (entry is Session) {
                            return _SessionCard(
                              session: entry,
                              onTap: () async {
                                await Navigator.push(
                                  context,
                                  MaterialPageRoute(
                                    builder: (_) => ShotLogPage(session: entry),
                                  ),
                                );
                                _load();
                              },
                              onDelete: () => _confirmDelete(context, entry),
                            );
                          }
                          final workout = entry as LiveWorkout;
                          return _LiveWorkoutCard(
                            workout: workout,
                            onTap: () => Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) =>
                                    LiveWorkoutSummaryPage(workout: workout),
                              ),
                            ),
                            onDelete: () =>
                                _confirmDeleteWorkout(context, workout),
                          );
                        },
                      ),
                    );
                  },
                ),
    );
  }

  void _confirmDelete(BuildContext context, Session session) {
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Delete session?'),
        content: Text('This will remove "${session.name}" from your history.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(context);
              _delete(session);
            },
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
  }

  void _confirmDeleteWorkout(BuildContext context, LiveWorkout workout) {
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Delete workout?'),
        content: const Text('This will remove this live workout from your history.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(context);
              _deleteWorkout(workout);
            },
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
  }
}

class _SessionCard extends StatelessWidget {
  final Session session;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  const _SessionCard({
    required this.session,
    required this.onTap,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final videoExists = File(session.videoPath).existsSync();

    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              // Video file indicator
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(
                  color: videoExists
                      ? colorScheme.primaryContainer
                      : colorScheme.errorContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  videoExists ? Icons.videocam_rounded : Icons.videocam_off_rounded,
                  color: videoExists
                      ? colorScheme.onPrimaryContainer
                      : colorScheme.onErrorContainer,
                  size: 28,
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      session.name,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _formatDate(session.createdAt),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurface.withValues(alpha: 0.6),
                      ),
                    ),
                    const SizedBox(height: 8),
                    // Wrap (not Row) so the chips reflow instead of overflowing
                    // on narrow phones or with 3-digit shot counts.
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        _StatChip(
                          label: '${session.totalShots} shot${session.totalShots == 1 ? '' : 's'}',
                          color: colorScheme.primary,
                        ),
                        if (session.totalShots > 0) ...[
                          _StatChip(
                            label: '${session.makes} made',
                            color: Colors.green,
                          ),
                          _StatChip(
                            label: '${session.makePercentage.toStringAsFixed(0)}%',
                            color: _makeColor(session.makePercentage),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              IconButton(
                icon: const Icon(Icons.delete_outline),
                color: colorScheme.onSurface.withValues(alpha: 0.4),
                onPressed: onDelete,
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _formatDate(DateTime dt) {
    final months = ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
    final hour = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final min = dt.minute.toString().padLeft(2, '0');
    final ampm = dt.hour < 12 ? 'AM' : 'PM';
    return '${months[dt.month - 1]} ${dt.day}, ${dt.year} · $hour:$min $ampm';
  }

  Color _makeColor(double pct) {
    if (pct >= 50) return Colors.green;
    if (pct >= 30) return Colors.orange;
    return Colors.red;
  }
}

/// History card for a saved live workout. Mirrors [_SessionCard] but carries a
/// live badge (no video) and surfaces the workout's headline figures.
class _LiveWorkoutCard extends StatelessWidget {
  final LiveWorkout workout;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  const _LiveWorkoutCard({
    required this.workout,
    required this.onTap,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final pct = workout.makePercentage;
    final pctColor = pct >= 50
        ? Colors.green
        : pct >= 30
            ? Colors.orange
            : Colors.red;

    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(
                  color: cs.tertiaryContainer,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  Icons.bolt_rounded,
                  color: cs.onTertiaryContainer,
                  size: 28,
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          'Live Workout',
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 1),
                          decoration: BoxDecoration(
                            color: cs.tertiary.withValues(alpha: 0.15),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            'LIVE',
                            style: TextStyle(
                              fontSize: 9,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 0.5,
                              color: cs.tertiary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _formatEntryDate(workout.createdAt),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurface.withValues(alpha: 0.6),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        _StatChip(
                          label: '${workout.total} shot${workout.total == 1 ? '' : 's'}',
                          color: cs.primary,
                        ),
                        if (workout.total > 0) ...[
                          _StatChip(
                            label: '${workout.makes} made',
                            color: Colors.green,
                          ),
                          _StatChip(
                            label: '${pct.toStringAsFixed(0)}%',
                            color: pctColor,
                          ),
                          if (workout.longestStreak > 1)
                            _StatChip(
                              label: '🔥 ${workout.longestStreak} streak',
                              color: Colors.orange,
                            ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              IconButton(
                icon: const Icon(Icons.delete_outline),
                color: cs.onSurface.withValues(alpha: 0.4),
                onPressed: onDelete,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Formats an entry timestamp like "Jul 24, 2026 · 3:07 PM".
String _formatEntryDate(DateTime dt) {
  const months = ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
  final hour = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
  final min = dt.minute.toString().padLeft(2, '0');
  final ampm = dt.hour < 12 ? 'AM' : 'PM';
  return '${months[dt.month - 1]} ${dt.day}, ${dt.year} · $hour:$min $ampm';
}

class _StatsHeader extends StatelessWidget {
  final List<Session> sessions;
  final List<LiveWorkout> workouts;
  const _StatsHeader({required this.sessions, this.workouts = const []});

  ({int makes, int shots}) _aggregate(DateTime? since) {
    int makes = 0, shots = 0;
    for (final s in sessions) {
      if (since != null && s.createdAt.isBefore(since)) continue;
      makes += s.makes;
      shots += s.totalShots;
    }
    for (final w in workouts) {
      if (since != null && w.createdAt.isBefore(since)) continue;
      makes += w.makes;
      shots += w.total;
    }
    return (makes: makes, shots: shots);
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final allTime   = _aggregate(null);
    final pastYear  = _aggregate(now.subtract(const Duration(days: 365)));
    final pastMonth = _aggregate(now.subtract(const Duration(days: 30)));
    final pastWeek  = _aggregate(now.subtract(const Duration(days: 7)));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Stats', style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(child: _StatCard(label: 'All Time',   makes: allTime.makes,   shots: allTime.shots)),
            const SizedBox(width: 8),
            Expanded(child: _StatCard(label: 'Past Year',  makes: pastYear.makes,  shots: pastYear.shots)),
          ],
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(child: _StatCard(label: 'Past Month', makes: pastMonth.makes, shots: pastMonth.shots)),
            const SizedBox(width: 8),
            Expanded(child: _StatCard(label: 'Past Week',  makes: pastWeek.makes,  shots: pastWeek.shots)),
          ],
        ),
      ],
    );
  }
}

class _StatCard extends StatelessWidget {
  final String label;
  final int makes;
  final int shots;
  const _StatCard({required this.label, required this.makes, required this.shots});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final pct = shots > 0 ? makes / shots * 100 : null;
    final pctColor = pct == null
        ? cs.onSurface.withValues(alpha: 0.4)
        : pct >= 50 ? Colors.green : pct >= 30 ? Colors.orange : Colors.red;

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurface.withValues(alpha: 0.55))),
            const SizedBox(height: 6),
            Text(
              '$makes / $shots',
              style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 2),
            Text(
              pct != null ? '${pct.toStringAsFixed(1)}%' : '—',
              style: theme.textTheme.bodySmall?.copyWith(color: pctColor, fontWeight: FontWeight.w600),
            ),
          ],
        ),
      ),
    );
  }
}

class _StatChip extends StatelessWidget {
  final String label;
  final Color color;

  const _StatChip({required this.label, required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

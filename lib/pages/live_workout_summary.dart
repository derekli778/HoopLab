import 'package:flutter/material.dart';
import 'package:hooplab/models/live_workout.dart';
import 'package:hooplab/utils/court_map.dart';
import 'package:hooplab/utils/shot_type_classifier.dart';
import 'package:hooplab/widgets/shot_heat_map.dart';

/// Full-screen detail for a saved live workout, opened from Session History.
class LiveWorkoutSummaryPage extends StatelessWidget {
  final LiveWorkout workout;

  const LiveWorkoutSummaryPage({super.key, required this.workout});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Live Workout'),
        backgroundColor: Colors.transparent,
        foregroundColor: Theme.of(context).colorScheme.onSurface,
        elevation: 0,
        centerTitle: true,
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
        child: LiveWorkoutSummaryView(workout: workout),
      ),
    );
  }
}

/// The stats + shot map for a live workout, without any scaffolding, so the same
/// summary can back both the detail page and the save-on-exit sheet.
class LiveWorkoutSummaryView extends StatelessWidget {
  final LiveWorkout workout;

  const LiveWorkoutSummaryView({super.key, required this.workout});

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
    final typeCounts = workout.shotTypeCounts;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Headline stats.
        Container(
          padding: const EdgeInsets.symmetric(vertical: 18, horizontal: 12),
          decoration: BoxDecoration(
            color: cs.primaryContainer.withValues(alpha: 0.5),
            borderRadius: BorderRadius.circular(16),
          ),
          // Four fixed-width columns overflow a narrow phone as soon as the
          // labels grow — 'Best streak' is already the widest thing on the row,
          // and a large Dynamic Type setting pushes the lot past the edge. Each
          // stat takes an equal share instead, and shrinks its own text to fit.
          child: Row(
            children: [
              Expanded(
                child: _Stat(
                  label: 'Made',
                  value: '${workout.makes}/${workout.total}',
                  color: Colors.green,
                ),
              ),
              _StatDivider(),
              Expanded(
                child: _Stat(
                  label: 'Make %',
                  value: '${pct.toStringAsFixed(0)}%',
                  color: pctColor,
                ),
              ),
              _StatDivider(),
              Expanded(
                child: _Stat(
                  label: 'Best streak',
                  value: '${workout.longestStreak}',
                  color: Colors.orange,
                ),
              ),
              _StatDivider(),
              Expanded(
                child: _Stat(
                  label: 'Misses',
                  value: '${workout.misses}',
                  color: Colors.red,
                ),
              ),
            ],
          ),
        ),
        if (typeCounts.isNotEmpty) ...[
          const SizedBox(height: 16),
          Text(
            'Shot types',
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              for (final type in ShotType.values)
                if ((typeCounts[type] ?? 0) > 0)
                  _TypeChip(label: type.label, count: typeCounts[type]!),
            ],
          ),
        ],
        const SizedBox(height: 16),
        Row(
          children: [
            Text(
              'Shot map',
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            const Spacer(),
            const ShotMapLegend(),
          ],
        ),
        const SizedBox(height: 8),
        ShotHeatMap(map: CourtShotMapper.fromLiveWorkout(workout)),
      ],
    );
  }
}

class _Stat extends StatelessWidget {
  final String label;
  final String value;
  final Color? color;

  const _Stat({required this.label, required this.value, this.color});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // Scale down rather than wrap or overflow: these sit four-across in a fixed
    // width, so a long label ('Best streak') or a scaled-up font has to give.
    // BoxFit.scaleDown only ever shrinks, so nothing changes at normal sizes.
    return Column(
      children: [
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            value,
            maxLines: 1,
            style: theme.textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.bold,
              color: color ?? theme.colorScheme.onSurface,
            ),
          ),
        ),
        const SizedBox(height: 2),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            label,
            maxLines: 1,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurface.withValues(alpha: 0.6),
            ),
          ),
        ),
      ],
    );
  }
}

class _StatDivider extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Container(
      height: 32,
      width: 1,
      color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.15),
    );
  }
}

class _TypeChip extends StatelessWidget {
  final String label;
  final int count;

  const _TypeChip({required this.label, required this.count});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: cs.onSurface.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        '$label · $count',
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: cs.onSurface.withValues(alpha: 0.75),
        ),
      ),
    );
  }
}


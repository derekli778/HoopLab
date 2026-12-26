import 'dart:ui';

/// A stretch of the video, plus the hoop the user picked for it.
///
/// [anchor] is a point in **native video pixels** that identifies the chosen
/// hoop — normally the centre of a detected rim box, but any tapped point
/// works. Nothing downstream needs the rim's exact geometry from here: every
/// stage of the pipeline already answers "which hoop?" as "the detected rim
/// nearest this point", so a user's tap slots straight into the existing rule.
class RimSection {
  /// Start of the section in video time, inclusive.
  final double startSeconds;

  /// End of the section in video time, exclusive (the last section runs to the
  /// end of the video).
  final double endSeconds;

  /// The chosen hoop, in native video pixels.
  final Offset anchor;

  const RimSection({
    required this.startSeconds,
    required this.endSeconds,
    required this.anchor,
  });

  double get duration => endSeconds - startSeconds;

  bool contains(double timeSeconds) =>
      timeSeconds >= startSeconds && timeSeconds < endSeconds;

  RimSection copyWith({
    double? startSeconds,
    double? endSeconds,
    Offset? anchor,
  }) => RimSection(
    startSeconds: startSeconds ?? this.startSeconds,
    endSeconds: endSeconds ?? this.endSeconds,
    anchor: anchor ?? this.anchor,
  );

  @override
  String toString() =>
      'RimSection(${startSeconds.toStringAsFixed(2)}s–'
      '${endSeconds.toStringAsFixed(2)}s @ '
      '${anchor.dx.toStringAsFixed(0)},${anchor.dy.toStringAsFixed(0)})';

  @override
  bool operator ==(Object other) =>
      other is RimSection &&
      other.startSeconds == startSeconds &&
      other.endSeconds == endSeconds &&
      other.anchor == anchor;

  @override
  int get hashCode => Object.hash(startSeconds, endSeconds, anchor);
}

/// Which hoop to analyse, over time.
///
/// The rest of HoopLab assumes one hoop per video and finds it by taking the
/// rim nearest the middle of the frame — the hoop the user was told to centre
/// while recording. That breaks down in two ordinary cases: a gym where a
/// background hoop sits closer to the middle than the one being shot at, and a
/// session where the shooter moves to a different basket partway through.
///
/// A [RimPlan] replaces that guess with the user's own answer: the video is cut
/// into sections, and each section carries the hoop chosen for it. Analysis
/// resolves the anchor for whatever moment it is looking at and picks the rim
/// nearest *that* point, so nothing else about the pipeline has to change.
///
/// An empty plan means "no choice was made" — callers fall back to the frame's
/// centre, which is exactly the old behaviour.
class RimPlan {
  /// Sections in video order. Contiguous and non-overlapping by construction,
  /// though lookups tolerate gaps rather than assuming it.
  final List<RimSection> sections;

  const RimPlan(this.sections);

  static const RimPlan empty = RimPlan(<RimSection>[]);

  /// One hoop for the whole video — what every existing flow effectively used,
  /// with the frame's centre as the anchor.
  factory RimPlan.single({
    required Offset anchor,
    required double durationSeconds,
  }) => RimPlan([
    RimSection(
      startSeconds: 0,
      endSeconds: durationSeconds > 0 ? durationSeconds : double.infinity,
      anchor: anchor,
    ),
  ]);

  bool get isEmpty => sections.isEmpty;

  bool get isNotEmpty => sections.isNotEmpty;

  int get length => sections.length;

  /// Index of the section covering [timeSeconds].
  ///
  /// Times before the first section resolve to the first, and times at or past
  /// the last to the last: a plan built from a slightly different duration (a
  /// re-trim, a probe that rounds differently) must never leave a moment
  /// without a hoop. Returns -1 only when the plan is empty.
  int indexAt(double timeSeconds) {
    if (sections.isEmpty) return -1;
    for (int i = 0; i < sections.length; i++) {
      if (timeSeconds < sections[i].endSeconds) return i;
    }
    return sections.length - 1;
  }

  /// The chosen hoop at [timeSeconds], or null when no choice was made.
  Offset? anchorAt(double timeSeconds) {
    final i = indexAt(timeSeconds);
    return i < 0 ? null : sections[i].anchor;
  }

  /// The interior split points — the moments the hoop changes. Excludes the
  /// start of the first section and the end of the last.
  List<double> get boundaries => [
    for (int i = 1; i < sections.length; i++) sections[i].startSeconds,
  ];

  /// Interior boundaries strictly inside `(startSeconds, endSeconds)`, in
  /// order. Analysis uses this to avoid ever treating one stretch of video as
  /// belonging to two different hoops.
  List<double> boundariesWithin(double startSeconds, double endSeconds) => [
    for (final b in boundaries)
      if (b > startSeconds && b < endSeconds) b,
  ];

  /// True when the user actually picked more than one hoop. Several sections
  /// pointing at the same rim (split, then set to the same hoop) is not a
  /// multi-rim video, and analysis can take the cheaper single-rim path.
  bool get usesMultipleRims {
    if (sections.length < 2) return false;
    final first = sections.first.anchor;
    for (final s in sections.skip(1)) {
      if ((s.anchor - first).distance > 1.0) return true;
    }
    return false;
  }

  /// Split the section containing [timeSeconds] in two, both halves keeping the
  /// current hoop until the user changes one.
  ///
  /// A split that would leave a sliver shorter than [minSectionSeconds] is
  /// refused (returns this plan unchanged): sections that short can't hold a
  /// whole shot, so they only ever cost the user a section to delete again.
  RimPlan splitAt(double timeSeconds, {double minSectionSeconds = 1.0}) {
    final i = indexAt(timeSeconds);
    if (i < 0) return this;
    final s = sections[i];
    if (timeSeconds - s.startSeconds < minSectionSeconds) return this;
    if (s.endSeconds - timeSeconds < minSectionSeconds) return this;
    return RimPlan([
      ...sections.sublist(0, i),
      s.copyWith(endSeconds: timeSeconds),
      s.copyWith(startSeconds: timeSeconds),
      ...sections.sublist(i + 1),
    ]);
  }

  /// Drop a section, handing its time to the neighbour that keeps the timeline
  /// contiguous (the previous section, or the next one when removing the
  /// first). A plan of one section is returned unchanged — every video has to
  /// have a hoop.
  RimPlan removeSection(int index) {
    if (index < 0 || index >= sections.length || sections.length < 2) {
      return this;
    }
    final removed = sections[index];
    final next = <RimSection>[...sections]..removeAt(index);
    if (index == 0) {
      next[0] = next[0].copyWith(startSeconds: removed.startSeconds);
    } else {
      next[index - 1] = next[index - 1].copyWith(
        endSeconds: removed.endSeconds,
      );
    }
    return RimPlan(next);
  }

  /// Point section [index] at a different hoop.
  RimPlan withAnchor(int index, Offset anchor) {
    if (index < 0 || index >= sections.length) return this;
    final next = <RimSection>[...sections];
    next[index] = next[index].copyWith(anchor: anchor);
    return RimPlan(next);
  }

  /// The same plan stretched or trimmed to a video of [durationSeconds].
  ///
  /// The plan is built against a probe of the video's duration; analysis probes
  /// it again (and trimming may have changed it outright). Rather than let a
  /// disagreement of a few frames strand the tail of the video, the last
  /// section always runs to the end. Sections that fall entirely past the end
  /// are dropped.
  RimPlan clampedTo(double durationSeconds) {
    if (sections.isEmpty || durationSeconds <= 0) return this;
    final kept = <RimSection>[];
    for (final s in sections) {
      if (s.startSeconds >= durationSeconds && kept.isNotEmpty) break;
      kept.add(
        s.copyWith(
          endSeconds: s.endSeconds > durationSeconds
              ? durationSeconds
              : s.endSeconds,
        ),
      );
    }
    if (kept.isEmpty) return this;
    kept[kept.length - 1] = kept.last.copyWith(endSeconds: durationSeconds);
    return RimPlan(kept);
  }

  @override
  String toString() => 'RimPlan(${sections.join(', ')})';

  @override
  bool operator ==(Object other) {
    if (other is! RimPlan || other.sections.length != sections.length) {
      return false;
    }
    for (int i = 0; i < sections.length; i++) {
      if (other.sections[i] != sections[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(sections);
}

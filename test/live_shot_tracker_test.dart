import 'package:flutter_test/flutter_test.dart';
import 'package:hooplab/models/clip.dart';
import 'package:hooplab/services/audio_feedback.dart';
import 'package:hooplab/utils/live_shot_tracker.dart';

Detection _det(
  String label,
  Offset c, {
  double w = 20,
  double h = 20,
  double confidence = 0.9,
}) =>
    Detection(
      trackId: 0,
      bbox: BoundingBox(
        x1: c.dx - w / 2,
        y1: c.dy - h / 2,
        x2: c.dx + w / 2,
        y2: c.dy + h / 2,
      ),
      confidence: confidence,
      timestamp: 0,
      label: label,
    );

const rim = Offset(100, 100);
Detection _rimDet() => _det('rim', rim, w: 60, h: 45);

/// Feed a ball path (null = ball not detected that frame, e.g. hidden in the
/// net) and return the last scored event. [extra] detections (a second rim) are
/// added to every frame.
LiveShotEvent? _feed(
  LiveShotTracker t,
  List<Offset?> path, {
  double start = 0,
  double step = 0.1,
  Offset? frameCenter,
  List<Detection> extra = const [],
}) {
  LiveShotEvent? ev;
  for (var i = 0; i < path.length; i++) {
    final p = path[i];
    final e = t.onDetections(
      [_rimDet(), ...extra, if (p != null) _det('ball', p)],
      start + i * step,
      frameCenter: frameCenter,
    );
    if (e != null) ev = e;
  }
  return ev;
}

void main() {
  // A made shot: ball arcs in, drops into the ring, is lost in the net for a
  // couple frames (occlusion — the signature of going through), reappears below,
  // then leaves the zone to finalise.
  const makePath = <Offset?>[
    Offset(300, 60), // far → arms
    Offset(200, 80), // enters rim zone
    Offset(140, 95),
    Offset(100, 100), // drops into the centre of the ring
    null, // lost in the net
    null,
    Offset(80, 200), // reappears below the rim
    Offset(40, 320), // leaves the zone → finalize
  ];

  // A miss: comes near the rim but stays wide, never through.
  const missPath = <Offset?>[
    Offset(400, 60), // far → arms
    Offset(300, 80),
    Offset(240, 95),
    Offset(200, 110), // near but wide
    Offset(180, 130),
    Offset(170, 160),
    Offset(200, 260), // leaves the zone → finalize
  ];

  group('LiveShotTracker', () {
    test('scores a make when the ball passes through the rim', () {
      final t = LiveShotTracker();
      final event = _feed(t, makePath);
      expect(event, isNotNull);
      expect(event!.made, isTrue);
      expect(t.makes, 1);
      expect(t.total, 1);
      expect(t.streak, 1);
    });

    test('reports a release spot away from the rim on a scored shot', () {
      // The shooter releases out to the right of the rim (rim at x=100, the ball
      // enters from x≈200+), so the release spot lands on that side rather than
      // on top of the rim.
      final t = LiveShotTracker();
      final event = _feed(t, makePath);
      expect(event!.releaseSpot, isNotNull);
      expect(event.releaseSpot!.dx, greaterThan(rim.dx));
    });

    test('scores a make through the edge of the rim opening', () {
      // Drops through the opening near the right edge and into the net — the
      // occlusion (lost frames) is what confirms it went through rather than
      // dropping in front of the rim.
      const edgeMake = <Offset?>[
        Offset(300, 60), // far → arms
        Offset(160, 95), // enters rim zone
        Offset(128, 100), // through the opening, right edge
        null, // lost in the net
        null,
        Offset(130, 200), // reappears below
        Offset(200, 320), // leaves the zone → finalize
      ];
      final t = LiveShotTracker();
      final event = _feed(t, edgeMake);
      expect(event, isNotNull);
      expect(event!.made, isTrue);
      expect(t.makes, 1);
    });

    test('scores a miss when the ball stays wide of the rim', () {
      final t = LiveShotTracker();
      final event = _feed(t, missPath);
      expect(event, isNotNull);
      expect(event!.made, isFalse);
      expect(t.misses, 1);
      expect(t.streak, 0);
    });

    test('builds a streak across consecutive makes and resets on a miss', () {
      final t = LiveShotTracker();
      double time = 0;
      for (var s = 0; s < 2; s++) {
        _feed(t, makePath, start: time);
        time += makePath.length * 0.1 + 2; // gap > refractory
      }
      expect(t.makes, 2);
      expect(t.streak, 2);

      _feed(t, missPath, start: time);
      expect(t.streak, 0);
      expect(t.total, 3);
    });
  });

  // The counter used to run up while nobody was shooting: any ball that came
  // near the rim in pixel space and left again was scored. These are the
  // everyday movements that were being counted.
  group('LiveShotTracker — things that are not shots', () {
    /// Feed a path and report what, if anything, the tracker scored.
    LiveShotTracker feed(List<Offset> path, {double step = 0.1}) {
      final t = LiveShotTracker();
      for (var i = 0; i < path.length; i++) {
        t.onDetections([_rimDet(), _det('ball', path[i])], i * step);
      }
      return t;
    }

    test('walking the ball up to the hoop and away scores nothing', () {
      // Crosses the whole rim zone at walking pace — the motion that made the
      // counter tick up while the user just stood there holding the ball.
      final t = feed(const [
        Offset(300, 100),
        Offset(280, 100),
        Offset(260, 100),
        Offset(240, 100),
        Offset(220, 100),
        Offset(200, 100),
        Offset(220, 100),
        Offset(240, 100),
        Offset(260, 100),
        Offset(280, 100),
        Offset(300, 100),
      ]);
      expect(t.total, 0);
      expect(t.lastRejectReason, contains('too slow'));
    });

    test('dribbling under the basket scores nothing', () {
      // Fast enough to pass the speed gate, but the ball never gets up to rim
      // height — no dribble does.
      final t = feed(const [
        Offset(100, 320),
        Offset(100, 260),
        Offset(100, 220),
        Offset(100, 190),
        Offset(100, 230),
        Offset(100, 280),
      ]);
      expect(t.total, 0);
      expect(t.lastRejectReason, 'never reached rim height');
    });

    test('another player\'s ball crossing the hoop scores nothing', () {
      // Ours sits still off to the side; theirs drops through the rim with a
      // higher confidence every frame. Scoring theirs was the classic "it
      // counted a shot I never took".
      final t = LiveShotTracker();
      const theirs = [
        Offset(100, 20),
        Offset(100, 60),
        Offset(100, 100),
        Offset(100, 140),
        Offset(100, 200),
        Offset(100, 320),
      ];
      for (var i = 0; i < theirs.length; i++) {
        t.onDetections(
          [
            _rimDet(),
            _det('ball', const Offset(400, 300)), // ours, conf 0.9
            _det('ball', theirs[i], confidence: 0.99),
          ],
          i * 0.1,
        );
      }
      expect(t.total, 0);
    });

    test('a ball loitering in the rim zone is abandoned, not scored', () {
      final t = LiveShotTracker();
      // Arrive at the rim quickly, then sit there well past the dwell limit.
      t.onDetections([_rimDet(), _det('ball', const Offset(400, 60))], 0);
      t.onDetections([_rimDet(), _det('ball', const Offset(180, 90))], 0.1);
      for (var i = 2; i < 60; i++) {
        t.onDetections([_rimDet(), _det('ball', const Offset(150, 95))], i * 0.1);
      }
      expect(t.total, 0);
      expect(t.lastRejectReason, 'at-rim timeout');
    });

    test('dribbling that projects up to rim height still scores nothing', () {
      // The ground rig points up from the floor, so a waist-high dribbled ball
      // near the camera lands *above* the rim on screen and passes both the
      // speed and the rim-height tests. What it cannot fake is the shape: a
      // shot turns over once, a dribble turns over on every bounce.
      final t = feed(const [
        Offset(300, 100), // far → arms
        Offset(200, 100), // into the rim zone
        Offset(180, 60), Offset(180, 160), // bounce
        Offset(180, 60), Offset(180, 160),
        Offset(180, 60), Offset(180, 160),
        Offset(180, 60), Offset(180, 160),
        Offset(400, 100), // walks away → finalise
      ]);
      expect(t.total, 0);
      expect(t.lastRejectReason, contains('direction changes'));
    });

    // A ball worked near the hoop that never rises clear of the hands: it passes
    // the speed, rim-height and arc tests, so only the shooting-motion gate can
    // reject it.
    const notAShot = <Offset?>[
      Offset(300, 100), // far → arms
      Offset(200, 90), // into the rim zone, up by the hands
      Offset(180, 60),
      Offset(180, 200), // back down — a bounce, not a shot
      Offset(400, 150), // away → finalise
    ];

    /// Feed [notAShot] with per-frame extra detections.
    LiveShotTracker feedWith(List<Detection> Function(int) extras) {
      final t = LiveShotTracker();
      for (var i = 0; i < notAShot.length; i++) {
        final p = notAShot[i];
        t.onDetections(
          [_rimDet(), ...extras(i), if (p != null) _det('ball', p)],
          i * 0.1,
        );
      }
      return t;
    }

    test('a "shoot" on another player does not make our ball a shot', () {
      // The shooter is whoever is nearest the ball; the `shoot` box belongs to
      // someone across the court. Accepting any `shoot` anywhere in frame let a
      // bystander's motion arm the gate for this attempt.
      final near = _det('person', const Offset(150, 300), w: 120, h: 400);
      final far = _det('person', const Offset(600, 300), w: 80, h: 400);
      final theirShoot = _det('shoot', const Offset(600, 200), w: 40, h: 40);
      final t = feedWith((_) => [near, far, theirShoot]);
      expect(t.total, 0);
      expect(t.lastRejectReason, contains('shooting motion'));
    });

    test('a single flickered "shoot" frame does not make it a shot', () {
      // The class fires for a frame here and there during gathers and dribbles.
      // One frame is noise; the gate needs it sustained.
      final person = _det('person', const Offset(150, 300), w: 120, h: 400);
      final shoot = _det('shoot', const Offset(150, 150), w: 40, h: 40);
      final t = feedWith((i) => [person, if (i == 2) shoot]);
      expect(t.total, 0);
      expect(t.lastRejectReason, contains('shooting motion'));
    });

    test('a ball track that re-seeds elsewhere does not fake shot speed', () {
      // The ball is walked slowly toward the hoop, the track is lost past its
      // coast window, and a ball re-seeds far away. Measuring "speed" across
      // that gap turned a stroll into a 6 rim-width/s shot.
      final t = LiveShotTracker();
      const path = <Offset?>[
        Offset(300, 100), // far → arms
        Offset(200, 100), // into the rim zone, walking pace
        Offset(190, 100),
        Offset(180, 100),
        Offset(170, 100),
        null, null, null, null, null, // track lost for 0.5 s
        Offset(400, 100), // re-seeds well away → finalise
      ];
      _feed(t, path);
      expect(t.total, 0);
      expect(t.lastRejectReason, contains('too slow'));
    });

    test('too little of the trajectory to judge scores nothing', () {
      // A single stray ball detection next to the rim is not a shot, however
      // convincing that one frame looks.
      final t = LiveShotTracker();
      t.onDetections([_rimDet(), _det('ball', const Offset(400, 40))], 0);
      t.onDetections([_rimDet(), _det('ball', const Offset(120, 95))], 0.1);
      for (var i = 2; i <= 9; i++) {
        t.onDetections([_rimDet()], i * 0.1);
      }
      expect(t.total, 0);
      expect(t.lastRejectReason, contains('ball samples'));
    });
  });

  group('LiveShotTracker — real shots still score', () {
    test('a swish lost in the net is scored a make once the ball stays gone',
        () {
      // The ball disappears into the net and never comes back out of the rim
      // zone, so there is no "left the rim" frame to finalise on.
      final t = LiveShotTracker();
      const arc = [
        Offset(300, 20),
        Offset(200, 50),
        Offset(150, 75),
        Offset(110, 95),
        Offset(100, 120),
      ];
      for (var i = 0; i < arc.length; i++) {
        t.onDetections([_rimDet(), _det('ball', arc[i])], i * 0.1);
      }
      for (var i = 5; i <= 12; i++) {
        t.onDetections([_rimDet()], i * 0.1); // ball lost in the net
      }
      expect(t.total, 1);
      expect(t.makes, 1);
    });

    test('a shot at the centred hoop is unaffected by a second hoop in frame',
        () {
      final t = LiveShotTracker();
      final other = _det('rim', const Offset(700, 110), w: 60, h: 45);
      _feed(t, makePath,
          frameCenter: const Offset(100, 100), extra: [other]);
      expect(t.total, 1);
      expect(t.makes, 1);
    });

    test('a real shot with the shooter and a "shoot" signal still scores', () {
      // person + shoot present in every frame → passes the shooting-motion gate.
      final t = LiveShotTracker();
      final person = _det('person', const Offset(60, 260), w: 70, h: 220);
      final shoot = _det('shoot', const Offset(60, 170), w: 40, h: 40);
      final event = _feed(t, makePath, extra: [person, shoot]);
      expect(event, isNotNull);
      expect(event!.made, isTrue);
      expect(t.makes, 1);
    });

    test('resetTracking drops the locks but keeps the score', () {
      final t = LiveShotTracker();
      _feed(t, makePath);
      expect(t.makes, 1);
      t.resetTracking();
      expect(t.makes, 1);
      expect(t.total, 1);
      t.reset();
      expect(t.total, 0);
    });
  });

  group('LiveShotTracker — shooting-motion gate', () {
    test('a fast pass through the rim with a bystander (no shoot, no release) '
        'is not scored', () {
      // The ball rips through the rim fast and at rim height (passes the speed
      // and height tests), but it never left the shooter's hands and there is no
      // `shoot` signal — so the shooting-motion gate rejects it.
      final t = LiveShotTracker();
      final person = _det('person', const Offset(400, 300), w: 70, h: 250);
      const pass = <Offset?>[
        Offset(420, 100), // far → arms
        Offset(340, 100),
        Offset(240, 100),
        Offset(140, 100), // through the rim zone, fast
        Offset(110, 100),
        Offset(200, 100),
        Offset(360, 100), // leaves → finalize
      ];
      _feed(t, pass, extra: [person]);
      expect(t.total, 0);
      expect(t.lastRejectReason, contains('shooting motion'));
    });
  });

  group('liveAnnouncement', () {
    LiveShotEvent ev({required bool made, int total = 1, int streak = 1}) =>
        LiveShotEvent(
          made: made,
          total: total,
          makes: made ? total : total - 1,
          misses: made ? 0 : 1,
          streak: streak,
        );

    test('says nothing when no options are enabled', () {
      expect(liveAnnouncement(ev(made: true), {}), isNull);
    });

    test('calls make/miss when enabled', () {
      expect(
        liveAnnouncement(ev(made: true), {LiveFeedbackType.makeMiss}),
        'Make',
      );
      expect(
        liveAnnouncement(ev(made: false), {LiveFeedbackType.makeMiss}),
        'Miss',
      );
    });

    test('announces a streak only on makes of 2+', () {
      expect(
        liveAnnouncement(
          ev(made: true, streak: 3),
          {LiveFeedbackType.streak},
        ),
        '3 in a row',
      );
      // streak of 1 → not announced
      expect(
        liveAnnouncement(
          ev(made: true, streak: 1),
          {LiveFeedbackType.streak},
        ),
        isNull,
      );
    });

    test('announces total shots with correct pluralisation', () {
      expect(
        liveAnnouncement(ev(made: true, total: 1), {LiveFeedbackType.total}),
        '1 shot',
      );
      expect(
        liveAnnouncement(ev(made: true, total: 5), {LiveFeedbackType.total}),
        '5 shots',
      );
    });

    test('combines enabled options in order', () {
      final phrase = liveAnnouncement(
        ev(made: true, total: 4, streak: 4),
        {LiveFeedbackType.makeMiss, LiveFeedbackType.streak, LiveFeedbackType.total},
      );
      expect(phrase, 'Make. 4 in a row. 4 shots');
    });
  });
}

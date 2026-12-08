import 'dart:async';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:logging/logging.dart';
import 'package:material_ui/material_ui.dart';
import 'package:one_dollar_unistroke_recognizer/one_dollar_unistroke_recognizer.dart';
import 'package:perfect_freehand/perfect_freehand.dart';
import 'package:saber/components/canvas/_circle_stroke.dart';
import 'package:saber/components/canvas/_rectangle_stroke.dart';
import 'package:saber/components/canvas/_stroke.dart';
import 'package:saber/data/prefs.dart';
import 'package:saber/data/tools/pen.dart';

/// Saber Fork: "hold to snap" shape recognition for the normal pens.
///
/// While drawing with a fountain pen, ballpoint pen or pencil, the user can
/// keep the stylus still at the end of a stroke. After [holdDuration] a shape
/// is recognized and shown as a preview ([preview]). When the stylus is
/// lifted, the stroke is replaced by the shape. Moving the stylus again
/// discards the preview.
///
/// Shapes are only stored as existing stroke types
/// ([Stroke], [RectangleStroke], [CircleStroke]), so the file format is
/// unchanged and notes stay readable in the original Saber.
abstract class HoldToSnap {
  static final log = Logger('HoldToSnap');

  /// How far (in logical screen pixels) the stylus may move while holding.
  static const holdRadiusScreenPixels = 8.0;

  /// Once a preview is shown, the stylus may move this many times
  /// [holdRadiusScreenPixels] before the preview is discarded, so the small
  /// slide when lifting the stylus doesn't cancel the snap.
  static const previewKeepFactor = 3.0;

  /// Minimum number of points of a stroke (excluding hold jitter).
  static const minPoints = 10;

  /// Minimum size (longest side of the bounding box, in page units) of a
  /// stroke to be converted. A page is 1000 units wide, so this is ~6% of the
  /// page width, i.e. bigger than normal handwriting.
  static const minSize = 60.0;

  /// Minimum score of the $1 recognizer (only used for lines).
  static const minScore = 0.75;

  /// Maximum mean distance of the stroke from a fitted shape, relative to the
  /// shape's size (radius for circles, half the mean side length for
  /// rectangles, a sixth of the perimeter for triangles).
  static const maxFitError = 0.10;

  /// A rectangle must fill at least this much of its bounding rectangle
  /// with its convex hull (an ellipse fills ~0.785).
  static const minRectFill = 0.86;

  /// Circles whose bounding rectangle is longer than this ratio are ovals,
  /// which can't be stored, so they aren't converted.
  static const maxCircleAspectRatio = 1.4;

  /// Rectangles rotated by at most this angle (radians, ~10°) are stored
  /// axis-aligned as a [RectangleStroke]; others as a polygon.
  static const maxRectTilt = 10 * pi / 180;

  /// Number of points closed strokes are resampled to before fitting.
  static const fitPoints = 128;

  /// Rectangles whose sides differ by at most this fraction become squares.
  static const squareTolerance = 0.12;

  /// A stroke is considered closed if its last 30% comes closer to its start
  /// than this fraction of its size (so overshooting the start is fine).
  static const closedThreshold = 0.25;

  /// Strokes with fewer points are resampled before recognition
  /// (the $1 recognizer needs at least 64 points).
  static const minRecognizerPoints = 96;

  /// The currently previewed shape, or null.
  static SnapShape? get preview => _preview;
  static SnapShape? _preview;

  /// Whether the last stroke returned by [Pen.onDragEnd] was snapped.
  static var lastStrokeWasSnapped = false;

  static Timer? _timer;
  static Offset? _anchor;
  static double _scale = 1;
  static VoidCallback? _onPreviewChanged;

  static bool get isEnabled => stows.holdToSnapEnabled.value;

  static Duration get holdDuration {
    final ms = stows.holdToSnapDelay.value;
    return Duration(milliseconds: ms.clamp(100, 5000));
  }

  /// Sets the current zoom [scale] (so the hold radius is independent of the
  /// zoom level) and a callback to repaint when the preview changes.
  static void configure({
    required double scale,
    required VoidCallback? onPreviewChanged,
  }) {
    _scale = scale > 0 && scale.isFinite ? scale : 1;
    _onPreviewChanged = onPreviewChanged;
  }

  /// Called when a new stroke starts.
  static void reset() {
    _timer?.cancel();
    _timer = null;
    _anchor = null;
    _preview = null;
  }

  /// Called for every new point of [stroke].
  static void onPoint(Stroke stroke, Offset position) {
    if (!isEnabled) return;

    final radius = holdRadiusScreenPixels / _scale;
    final anchor = _anchor;
    if (anchor != null) {
      final distance = (position - anchor).distance;
      // Still holding: let the timer run.
      if (distance <= radius) return;
      // Keep the preview while the stylus only slides a little when lifted.
      if (_preview != null && distance <= radius * previewKeepFactor) return;
    }

    // Moved: restart the hold timer and discard any preview.
    _anchor = position;
    _timer?.cancel();
    if (_preview != null) {
      _preview = null;
      _onPreviewChanged?.call();
    }
    _timer = Timer(holdDuration, () {
      _timer = null;
      if (!identical(Pen.currentStroke, stroke)) return;
      _preview = detect(stroke);
      if (_preview != null) {
        log.info('Hold detected ${_preview.runtimeType}');
        HapticFeedback.selectionClick();
        _onPreviewChanged?.call();
      }
    });
  }

  /// Called when the stroke ends. Returns the previewed shape (if any)
  /// and resets the state.
  static SnapShape? finish() {
    final shape = _preview;
    reset();
    return shape;
  }

  /// Recognizes a shape in [stroke], or returns null if the stroke is
  /// too small, too short or not a supported shape.
  ///
  /// Open strokes can only become lines. Closed strokes are fitted to a
  /// circle, a rectangle and a triangle, and the best fit wins. (The $1
  /// recognizer only knows one rectangle template starting at the top left
  /// corner, so it mistakes most hand-drawn rectangles for circles.)
  @visibleForTesting
  static SnapShape? detect(Stroke stroke) {
    final points = stroke.pointsView;
    if (points.length < minPoints) return null;

    final bounds = _boundingBox(points);
    final size = max(bounds.width, bounds.height);
    if (size < minSize) return null;

    if (_isClosed(points, size)) return _detectClosedShape(points);
    return _detectLine(points);
  }

  static bool _isClosed(List<Offset> points, double size) {
    final start = points.first;
    final maxGap = closedThreshold * size;
    for (var i = (points.length * 0.7).floor(); i < points.length; i++) {
      if ((points[i] - start).distance <= maxGap) return true;
    }
    return false;
  }

  static SnapLine? _detectLine(List<PointVector> points) {
    final RecognizedUnistroke? recognized;
    try {
      recognized = recognizeUnistroke(
        // The recognizer needs at least 64 points
        resample(points, minRecognizerPoints),
        overrideReferenceUnistrokes: default$1Unistrokes
            .where((u) => u.name == DefaultUnistrokeNames.line)
            .toList(),
      );
    } catch (e) {
      log.warning('Line recognition failed: $e');
      return null;
    }
    // `!(a >= b)` also rejects NaN scores
    if (recognized == null || !(recognized.score >= minScore)) return null;
    if (recognized.name != DefaultUnistrokeNames.line) return null;
    final (a, b) = Stroke.snapLine(points.first, points.last);
    if ((b - a).distance < minSize) return null;
    return SnapLine(a, b);
  }

  static SnapShape? _detectClosedShape(List<Offset> rawPoints) {
    final points = resampleEvenly(rawPoints, fitPoints);
    final hull = convexHull(points);
    if (hull.length < 3) return null;
    final hullArea = _polygonArea(hull);
    if (!(hullArea > 0)) return null;

    // Circle: centroid and mean distance
    final center = _centroid(points);
    var radius = 0.0;
    for (final p in points) {
      radius += (p - center).distance;
    }
    radius /= points.length;
    var circleError = 0.0;
    for (final p in points) {
      circleError += ((p - center).distance - radius).abs();
    }
    circleError /= points.length * radius;

    // Rectangle: minimum-area bounding rectangle of the hull
    final rect = minAreaRect(hull);
    final rectError =
        _meanDistanceToPolygon(points, rect.corners) /
        ((rect.width + rect.height) / 4);
    final rectFill = hullArea / (rect.width * rect.height);

    // Triangle: largest triangle with corners on the hull
    final triangle = _largestTriangle(hull);
    var trianglePerimeter = 0.0;
    for (var i = 0; i < 3; i++) {
      trianglePerimeter += (triangle[i] - triangle[(i + 1) % 3]).distance;
    }
    final triangleError =
        _meanDistanceToPolygon(points, triangle) / (trianglePerimeter / 6);

    final bestError = [circleError, rectError, triangleError].reduce(min);
    // `!(a <= b)` also rejects NaN errors
    if (!(bestError <= maxFitError)) return null;

    if (bestError == circleError) {
      final longer = max(rect.width, rect.height);
      final shorter = min(rect.width, rect.height);
      if (longer > shorter * maxCircleAspectRatio) return null;
      return SnapCircle(center, radius);
    }
    if (bestError == rectError) {
      if (rectFill < minRectFill) return null;
      // Angle of the rectangle relative to the nearest axis
      var tilt = rect.angle % (pi / 2);
      if (tilt > pi / 4) tilt -= pi / 2;
      if (tilt.abs() <= maxRectTilt) {
        // The fitted rectangle's "width" lies along [rect.angle], which may
        // be closer to vertical than horizontal.
        final isUpright = cos(rect.angle).abs() < sin(rect.angle).abs();
        return SnapRect(
          squarify(
            Rect.fromCenter(
              center: rect.center,
              width: isUpright ? rect.height : rect.width,
              height: isUpright ? rect.width : rect.height,
            ),
          ),
        );
      }
      return SnapPolygon(rect.corners);
    }
    return SnapPolygon(triangle);
  }

  /// Returns [points] resampled to exactly [count] points evenly spaced
  /// along the path.
  @visibleForTesting
  static List<Offset> resampleEvenly(List<Offset> points, int count) {
    if (points.length < 2) return points;
    var totalLength = 0.0;
    for (var i = 1; i < points.length; i++) {
      totalLength += (points[i] - points[i - 1]).distance;
    }
    if (totalLength <= 0) return points;

    final interval = totalLength / (count - 1);
    final result = <Offset>[points.first];
    var accumulated = 0.0;
    var prev = points.first;
    var i = 1;
    while (i < points.length && result.length < count - 1) {
      final next = points[i];
      final segment = (next - prev).distance;
      if (accumulated + segment >= interval && segment > 0) {
        final t = (interval - accumulated) / segment;
        final point = Offset.lerp(prev, next, t)!;
        result.add(point);
        prev = point;
        accumulated = 0;
      } else {
        accumulated += segment;
        prev = next;
        i++;
      }
    }
    while (result.length < count) {
      result.add(points.last);
    }
    return result;
  }

  /// The convex hull of [points] (Andrew's monotone chain).
  @visibleForTesting
  static List<Offset> convexHull(List<Offset> points) {
    final sorted = points.toSet().toList()
      ..sort(
        (a, b) => a.dx != b.dx ? a.dx.compareTo(b.dx) : a.dy.compareTo(b.dy),
      );
    if (sorted.length < 3) return sorted;
    double cross(Offset o, Offset a, Offset b) =>
        (a.dx - o.dx) * (b.dy - o.dy) - (a.dy - o.dy) * (b.dx - o.dx);
    final lower = <Offset>[];
    for (final p in sorted) {
      while (lower.length >= 2 &&
          cross(lower[lower.length - 2], lower.last, p) <= 0) {
        lower.removeLast();
      }
      lower.add(p);
    }
    final upper = <Offset>[];
    for (final p in sorted.reversed) {
      while (upper.length >= 2 &&
          cross(upper[upper.length - 2], upper.last, p) <= 0) {
        upper.removeLast();
      }
      upper.add(p);
    }
    return [
      ...lower.sublist(0, lower.length - 1),
      ...upper.sublist(0, upper.length - 1),
    ];
  }

  /// The minimum-area rectangle containing the convex [hull]
  /// (one of its sides lies on a hull edge).
  @visibleForTesting
  static ({
    List<Offset> corners,
    double angle,
    double width,
    double height,
    Offset center,
  })
  minAreaRect(List<Offset> hull) {
    var bestArea = double.infinity;
    var best = (
      corners: <Offset>[],
      angle: 0.0,
      width: 0.0,
      height: 0.0,
      center: Offset.zero,
    );
    for (var i = 0; i < hull.length; i++) {
      final edge = hull[(i + 1) % hull.length] - hull[i];
      if (edge.distance == 0) continue;
      final angle = atan2(edge.dy, edge.dx);
      final c = cos(angle), s = sin(angle);
      var minU = double.infinity, maxU = double.negativeInfinity;
      var minV = double.infinity, maxV = double.negativeInfinity;
      for (final p in hull) {
        final u = p.dx * c + p.dy * s;
        final v = -p.dx * s + p.dy * c;
        minU = min(minU, u);
        maxU = max(maxU, u);
        minV = min(minV, v);
        maxV = max(maxV, v);
      }
      final area = (maxU - minU) * (maxV - minV);
      if (area < bestArea) {
        bestArea = area;
        Offset toXY(double u, double v) => Offset(u * c - v * s, u * s + v * c);
        best = (
          corners: [
            toXY(minU, minV),
            toXY(maxU, minV),
            toXY(maxU, maxV),
            toXY(minU, maxV),
          ],
          angle: angle,
          width: maxU - minU,
          height: maxV - minV,
          center: toXY((minU + maxU) / 2, (minV + maxV) / 2),
        );
      }
    }
    return best;
  }

  /// The largest-area triangle with corners on [hull].
  static List<Offset> _largestTriangle(List<Offset> hull) {
    // Limit the hull to ~40 points so this stays fast (O(n³)).
    final step = (hull.length / 40).ceil();
    final h = [for (var i = 0; i < hull.length; i += step) hull[i]];
    var bestArea = -1.0;
    var best = [h[0], h[0], h[0]];
    for (var i = 0; i < h.length; i++) {
      for (var j = i + 1; j < h.length; j++) {
        for (var k = j + 1; k < h.length; k++) {
          final area = _polygonArea([h[i], h[j], h[k]]);
          if (area > bestArea) {
            bestArea = area;
            best = [h[i], h[j], h[k]];
          }
        }
      }
    }
    return best;
  }

  static double _polygonArea(List<Offset> polygon) {
    var sum = 0.0;
    for (var i = 0; i < polygon.length; i++) {
      final a = polygon[i], b = polygon[(i + 1) % polygon.length];
      sum += a.dx * b.dy - b.dx * a.dy;
    }
    return sum.abs() / 2;
  }

  static Offset _centroid(List<Offset> points) {
    var x = 0.0, y = 0.0;
    for (final p in points) {
      x += p.dx;
      y += p.dy;
    }
    return Offset(x / points.length, y / points.length);
  }

  static double _meanDistanceToPolygon(
    List<Offset> points,
    List<Offset> polygon,
  ) {
    var total = 0.0;
    for (final p in points) {
      var nearest = double.infinity;
      for (var i = 0; i < polygon.length; i++) {
        nearest = min(
          nearest,
          _distanceToSegment(p, polygon[i], polygon[(i + 1) % polygon.length]),
        );
      }
      total += nearest;
    }
    return total / points.length;
  }

  static double _distanceToSegment(Offset p, Offset a, Offset b) {
    final ab = b - a;
    final lengthSquared = ab.distanceSquared;
    if (lengthSquared == 0) return (p - a).distance;
    final t = (((p.dx - a.dx) * ab.dx + (p.dy - a.dy) * ab.dy) / lengthSquared)
        .clamp(0.0, 1.0);
    return (p - (a + ab * t)).distance;
  }

  /// Returns [points] resampled to [count] points evenly spaced along the
  /// path, if there are fewer than [count] points. Otherwise returns
  /// [points] unchanged.
  @visibleForTesting
  static List<Offset> resample(List<Offset> points, int count) {
    if (points.length >= count || points.length < 2) return points;

    var totalLength = 0.0;
    for (var i = 1; i < points.length; i++) {
      totalLength += (points[i] - points[i - 1]).distance;
    }
    if (totalLength <= 0) return points;

    final interval = totalLength / (count - 1);
    final result = <Offset>[points.first];
    var accumulated = 0.0;
    var prev = points.first;
    var i = 1;
    while (i < points.length && result.length < count - 1) {
      final next = points[i];
      final segment = (next - prev).distance;
      if (accumulated + segment >= interval && segment > 0) {
        final t = (interval - accumulated) / segment;
        final point = Offset.lerp(prev, next, t)!;
        result.add(point);
        prev = point;
        accumulated = 0;
      } else {
        accumulated += segment;
        prev = next;
        i++;
      }
    }
    while (result.length < count) {
      result.add(points.last);
    }
    return result;
  }

  /// Turns [rect] into a square if its sides differ by at most
  /// [squareTolerance].
  @visibleForTesting
  static Rect squarify(Rect rect) {
    final longer = max(rect.width, rect.height);
    final shorter = min(rect.width, rect.height);
    if (longer <= 0) return rect;
    if ((longer - shorter) / longer > squareTolerance) return rect;
    final side = (rect.width + rect.height) / 2;
    return Rect.fromCenter(center: rect.center, width: side, height: side);
  }

  static Rect _boundingBox(List<Offset> points) {
    var minX = double.infinity, minY = double.infinity;
    var maxX = double.negativeInfinity, maxY = double.negativeInfinity;
    for (final p in points) {
      minX = min(minX, p.dx);
      minY = min(minY, p.dy);
      maxX = max(maxX, p.dx);
      maxY = max(maxY, p.dy);
    }
    return Rect.fromLTRB(minX, minY, maxX, maxY);
  }

  /// Options for polygon strokes: no smoothing/tapering so corners stay sharp.
  static StrokeOptions _polygonOptions(Stroke raw) =>
      Pen.shapePenOptions.copyWith(size: raw.options.size, isComplete: true);
}

/// A recognized shape, see [HoldToSnap].
sealed class SnapShape {
  const new();

  /// Converts the freehand [raw] stroke into the snapped stroke.
  Stroke toStroke(Stroke raw);

  /// Draws the preview.
  void paint(Canvas canvas, Paint paint);
}

class SnapLine extends SnapShape {
  const new(this.start, this.end);
  final PointVector start, end;

  @override
  Stroke toStroke(Stroke raw) {
    // Same as the existing "auto straighten lines" conversion:
    // a normal stroke with the same tool, color and options.
    return raw..convertToLine();
  }

  @override
  void paint(Canvas canvas, Paint paint) => canvas.drawLine(start, end, paint);
}

class SnapRect extends SnapShape {
  const new(this.rect);
  final Rect rect;

  @override
  Stroke toStroke(Stroke raw) => RectangleStroke(
    color: raw.color,
    pressureEnabled: false,
    options: HoldToSnap._polygonOptions(raw),
    pageIndex: raw.pageIndex,
    page: raw.page,
    // RectangleStroke doesn't store its tool, it is always loaded as a
    // shape pen stroke. Use that here too, so it looks the same after
    // reopening the note.
    toolId: .shapePen,
    rect: rect,
  );

  @override
  void paint(Canvas canvas, Paint paint) => canvas.drawRect(rect, paint);
}

class SnapCircle extends SnapShape {
  const new(this.center, this.radius);
  final Offset center;
  final double radius;

  @override
  Stroke toStroke(Stroke raw) => CircleStroke(
    color: raw.color,
    pressureEnabled: false,
    options: HoldToSnap._polygonOptions(raw),
    pageIndex: raw.pageIndex,
    page: raw.page,
    // See [SnapRect.toStroke].
    toolId: .shapePen,
    center: center,
    radius: radius,
  );

  @override
  void paint(Canvas canvas, Paint paint) =>
      canvas.drawCircle(center, radius, paint);
}

class SnapPolygon extends SnapShape {
  new(List<Offset> vertices) : vertices = List.unmodifiable(vertices);
  final List<Offset> vertices;

  /// Distance between sampled points along the edges, in page units.
  static const sampleSpacing = 4.0;

  /// The closed outline, densely sampled along each edge.
  List<Offset> get sampledOutline {
    final result = <Offset>[];
    for (var i = 0; i < vertices.length; i++) {
      final a = vertices[i];
      final b = vertices[(i + 1) % vertices.length];
      final steps = max(1, ((b - a).distance / sampleSpacing).ceil());
      for (var s = 0; s < steps; s++) {
        result.add(Offset.lerp(a, b, s / steps)!);
      }
    }
    result.add(vertices.first);
    return result;
  }

  @override
  Stroke toStroke(Stroke raw) => Stroke(
    color: raw.color,
    pressureEnabled: false,
    options: HoldToSnap._polygonOptions(raw),
    pageIndex: raw.pageIndex,
    page: raw.page,
    toolId: raw.toolId,
  )..addPoints(sampledOutline);

  @override
  void paint(Canvas canvas, Paint paint) =>
      canvas.drawPath(Path()..addPolygon(vertices, true), paint);
}

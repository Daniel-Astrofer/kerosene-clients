import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:kerosene/core/motion/app_motion.dart';
import 'package:kerosene/core/performance/app_interaction_busy.dart';
import 'package:kerosene/core/performance/kerosene_graphics_policy.dart';
import 'package:kerosene/core/providers/shader_provider.dart';
import 'package:kerosene/features/home/presentation/providers/home_scroll_busy_provider.dart';
import 'package:kerosene/features/home/presentation/screens/home_screen.dart'
    show HomeLedgerBalanceView, homeLedgerBalanceViewProvider;
import 'package:kerosene/features/home/presentation/widgets/home_stage_atmosphere.dart';
import 'package:kerosene/features/home/scene/models/home_scene.dart';
import 'package:kerosene/features/home/scene/providers/aurora_interaction_provider.dart';
import 'package:kerosene/features/home/scene/providers/scene_provider.dart';

/// GPU diffuse edge halo behind the home header.
///
/// Mounted once in the balance sliver. A static upper extension keeps deep
/// pull-to-refresh areas continuous without per-frame position adjustments.
class SceneGeminiGlowBackground extends ConsumerStatefulWidget {
  final double verticalOriginPx;
  final double logicalHeightPx;

  const SceneGeminiGlowBackground({
    super.key,
    required this.verticalOriginPx,
    required this.logicalHeightPx,
  });

  @override
  ConsumerState<SceneGeminiGlowBackground> createState() =>
      _SceneGeminiGlowBackgroundState();
}

class _SceneGeminiGlowBackgroundState
    extends ConsumerState<SceneGeminiGlowBackground>
    with SingleTickerProviderStateMixin {
  // Visual (smoothed) state — only these feed the shader.
  Color _primary = const Color(0xFF4D7EFF);
  Color _secondary = const Color(0xFF9B7BFF);
  double _intensity = 0.24;
  double _theater = 0;
  double _surge = 0;

  // Targets ease into the shader unless reduced motion requests a static state.
  Color _primaryTarget = const Color(0xFF4D7EFF);
  Color _secondaryTarget = const Color(0xFF9B7BFF);
  double _intensityTarget = 0.24;
  double _theaterTarget = 0;

  String _lastSceneId = '';
  bool _lastActive = false;
  bool _seeded = false;

  late final Ticker _ticker;
  final ValueNotifier<int> _paintRevision = ValueNotifier<int>(0);
  double _seconds = 0;
  Duration? _lastTick;
  bool _ticking = false;
  bool _reduceMotion = false;
  bool _allowMotion = true;
  bool _interactionBusy = false;

  ui.FragmentShader? _shader;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _ensureTicking();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _ensureTicking();
  }

  @override
  void dispose() {
    _ticker.dispose();
    _paintRevision.dispose();
    _shader?.dispose();
    super.dispose();
  }

  void _ensureTicking() {
    if (!mounted) return;
    _reduceMotion = KeroseneMotion.reduceMotion(context);
    final enabled = TickerMode.valuesOf(context).enabled;
    final want =
        !_reduceMotion && enabled && _allowMotion && !_interactionBusy;
    if (want && !_ticking) {
      _lastTick = null;
      _ticker.start();
      _ticking = true;
    } else if (!want && _ticking) {
      _ticker.stop();
      _ticking = false;
      _lastTick = null;
    }
    if (_reduceMotion || !_allowMotion) _settleVisualState();
  }

  void _settleVisualState() {
    _primary = _primaryTarget;
    _secondary = _secondaryTarget;
    _intensity = _intensityTarget;
    _theater = _theaterTarget;
    _surge = 0;
  }

  Color _lerpColor(Color a, Color b, double t) {
    return Color.lerp(a, b, t.clamp(0.0, 1.0)) ?? b;
  }

  void _onTick(Duration elapsed) {
    final last = _lastTick;
    _lastTick = elapsed;
    if (last == null) return;
    final dt = ((elapsed - last).inMicroseconds / 1e6).clamp(0.0, 1 / 30);
    if (dt <= 0) return;

    final timeScale = (1.0 - 0.28 * _theater.clamp(0.0, 1.0)).clamp(0.42, 1.0);
    _seconds += dt * timeScale;

    final risingTheater = _theaterTarget > _theater;
    final theaterK = risingTheater ? 1.6 : 1.4;
    final theaterAlpha = (1.0 - _expNeg(theaterK * dt)).clamp(0.0, 1.0);
    _theater += (_theaterTarget - _theater) * theaterAlpha;

    _intensity += (_intensityTarget - _intensity) * (1.0 - _expNeg(1.8 * dt));
    _primary = _lerpColor(_primary, _primaryTarget, 1.0 - _expNeg(1.6 * dt));
    _secondary =
        _lerpColor(_secondary, _secondaryTarget, 1.0 - _expNeg(1.6 * dt));

    // Soft exponential surge decay (enter bloom).
    if (_surge > 0.001) {
      _surge *= mathExpDecay(dt, halfLife: 0.45);
      if (_surge < 0.004) _surge = 0;
    }

    if ((_theaterTarget - _theater).abs() < 0.004) {
      _theater = _theaterTarget;
    }
    if ((_intensityTarget - _intensity).abs() < 0.004) {
      _intensity = _intensityTarget;
    }

    // Repaint the CustomPainter directly without marking the widget element dirty.
    _paintRevision.value++;
  }

  double _expNeg(double x) {
    // Fast approx for e^-x in the small-x regime used here.
    final t = x.clamp(0.0, 8.0);
    return 1.0 /
        (1.0 + t + (t * t) / 2.0 + (t * t * t) / 6.0 + (t * t * t * t) / 24.0);
  }

  /// Approx. exp decay via half-life (seconds).
  double mathExpDecay(double dt, {required double halfLife}) {
    final k = 0.693147 / halfLife.clamp(0.05, 8.0);
    return (1.0 - (k * dt).clamp(0.0, 0.95));
  }

  void _applySceneTargets(HomeScene scene) {
    final bg = scene.background;
    final theaterPiece = scene.hasForegroundContent;

    if (theaterPiece) {
      _primaryTarget = bg.primary ?? _primaryTarget;
      _secondaryTarget = bg.secondary ?? const Color(0xFF6B8CFF);
      // Scene content changes the tint without making the halo brighter.
      _intensityTarget = (bg.intensity * 0.64).clamp(0.20, 0.30);
      // Partial theater channel: color shift without neon takeover.
      _theaterTarget = 0.42;
    } else {
      // Resting / wallet halo uses the ledger's semantic accent.
      try {
        final view = ref.read(homeLedgerBalanceViewProvider);
        final wash = restingWashAccentFor(view);
        _primaryTarget = bg.primary ?? wash;
        // Prefer ledger wash when scene still carries default blue.
        if (bg.primary == null || scene.id == 'resting' || scene.id == 'idle') {
          _primaryTarget = wash;
        }
        // Onchain: warm orange companion — never purple (reads pink on amber).
        if (view == HomeLedgerBalanceView.onChain) {
          _primaryTarget = wash;
          _secondaryTarget = restingWashSecondaryFor(view);
        } else {
          _secondaryTarget = bg.secondary ?? restingWashSecondaryFor(view);
        }
      } catch (_) {
        _primaryTarget = bg.primary ?? const Color(0xFF4D7EFF);
        _secondaryTarget = bg.secondary ?? const Color(0xFF9B7BFF);
      }
      final base = bg.isActive ? bg.intensity : 0.36;
      _intensityTarget = (base * 0.64).clamp(0.20, 0.30);
      _theaterTarget = 0.0;
    }

    final id = scene.id;
    final wasTheater = _lastActive;
    if (theaterPiece &&
        (!wasTheater || (id.isNotEmpty && id != _lastSceneId))) {
      // A small lift acknowledges new content without a flash.
      if (!_reduceMotion && _allowMotion) {
        _surge = (_surge * 0.25 + 0.12).clamp(0.0, 0.18);
        ref.read(homeAuroraInteractionProvider).pulseFromScene(strength: 0.4);
      }
    } else if (wasTheater && !theaterPiece) {
      // Exit handled by theaterTarget→0 lerp; tiny residual glow.
      _surge = (_surge * 0.35).clamp(0.0, 0.2);
    }
    _lastSceneId = id;
    _lastActive = theaterPiece;
  }

  void _bindShader(ui.FragmentProgram program) {
    if (_shader != null) return;
    _shader = program.fragmentShader();
  }

  @override
  Widget build(BuildContext context) {
    final policy = ref.watch(graphicsPolicyProvider);
    final scrollBusy = ref.watch(homeScrollBusyProvider);
    final transitionBusy = ref.watch(routeTransitionBusyProvider);

    final nextAllowMotion =
        policy.allowAuroraShaderMotion && policy.allowAmbientGpuLoops;
    final nextBusy = scrollBusy || transitionBusy;
    if (_allowMotion != nextAllowMotion || _interactionBusy != nextBusy) {
      _allowMotion = nextAllowMotion;
      _interactionBusy = nextBusy;
      _ensureTicking();
    }

    ref.listen<HomeScene>(homeSceneProvider, (_, next) {
      _applySceneTargets(next);
      if (_reduceMotion || !_allowMotion) {
        _settleVisualState();
        _paintRevision.value++;
      }
    });

    ref.listen(homeLedgerBalanceViewProvider, (prev, next) {
      if (prev == next) return;
      final scene = ref.read(homeSceneProvider);
      // Scene notifier retints resting aurora; we only add a soft pulse.
      if (!scene.hasForegroundContent && !_reduceMotion && _allowMotion) {
        _surge = (_surge * 0.25 + 0.10).clamp(0.0, 0.16);
      }
    });

    // One-shot seed (listens handle subsequent updates — avoid per-build resets).
    if (!_seeded) {
      _seeded = true;
      _applySceneTargets(ref.read(homeSceneProvider));
      _settleVisualState();
    }

    final programAsync = ref.watch(geminiGlowShaderProvider);
    final program = programAsync.asData?.value;
    if (program == null) {
      return const SizedBox.shrink();
    }
    _bindShader(program);
    final shader = _shader;
    if (shader == null) return const SizedBox.shrink();

    // One extended canvas anchored to the balance sliver.
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          isComplex: true,
          willChange: _ticking,
          painter: _GeminiGlowShaderPainter(
            repaint: _paintRevision,
            shader: shader,
            readTimeSec: () => _seconds,
            readIntensity: () => _intensity.clamp(0.0, 1.0),
            readTheater: () => _theater.clamp(0.0, 1.0),
            readSurge: () => _surge.clamp(0.0, 1.0),
            readPrimary: () => _primary,
            readSecondary: () => _secondary,
            verticalOriginPx: widget.verticalOriginPx,
            logicalHeightPx: widget.logicalHeightPx,
          ),
          child: const SizedBox.expand(),
        ),
      ),
    );
  }
}

class _GeminiGlowShaderPainter extends CustomPainter {
  static final Float32List _uniformBuffer = Float32List(17);
  static final Paint _shaderPaint = Paint()..isAntiAlias = true;

  final ui.FragmentShader shader;
  final double Function() readTimeSec;
  final double Function() readIntensity;
  final double Function() readTheater;
  final double Function() readSurge;
  final Color Function() readPrimary;
  final Color Function() readSecondary;
  final double verticalOriginPx;
  final double logicalHeightPx;

  const _GeminiGlowShaderPainter({
    required Listenable repaint,
    required this.shader,
    required this.readTimeSec,
    required this.readIntensity,
    required this.readTheater,
    required this.readSurge,
    required this.readPrimary,
    required this.readSecondary,
    required this.verticalOriginPx,
    required this.logicalHeightPx,
  }) : super(repaint: repaint);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final primary = readPrimary();
    final secondary = readSecondary();

    // Uniform order must match gemini_glow.frag:
    // 0-1 uSize, 2 uTime, 3 uPull, 4 uIntensity, 5 uTheater, 6 uSurge,
    // 7-10 uPrimary, 11-14 uSecondary,
    // 15 uVerticalOriginPx, 16 uLogicalHeightPx
    _uniformBuffer[0] = size.width;
    _uniformBuffer[1] = size.height;
    _uniformBuffer[2] = readTimeSec();
    _uniformBuffer[3] = 0.0;
    _uniformBuffer[4] = readIntensity();
    _uniformBuffer[5] = readTheater();
    _uniformBuffer[6] = readSurge();
    _uniformBuffer[7] = primary.r;
    _uniformBuffer[8] = primary.g;
    _uniformBuffer[9] = primary.b;
    _uniformBuffer[10] = primary.a;
    _uniformBuffer[11] = secondary.r;
    _uniformBuffer[12] = secondary.g;
    _uniformBuffer[13] = secondary.b;
    _uniformBuffer[14] = secondary.a;
    _uniformBuffer[15] = verticalOriginPx;
    _uniformBuffer[16] = logicalHeightPx;

    for (var i = 0; i < 17; i++) {
      shader.setFloat(i, _uniformBuffer[i]);
    }

    _shaderPaint.shader = shader;
    canvas.drawRect(
      Offset.zero & size,
      _shaderPaint,
    );
  }

  @override
  bool shouldRepaint(covariant _GeminiGlowShaderPainter oldDelegate) {
    return oldDelegate.verticalOriginPx != verticalOriginPx ||
        oldDelegate.logicalHeightPx != logicalHeightPx ||
        oldDelegate.shader != shader;
  }
}

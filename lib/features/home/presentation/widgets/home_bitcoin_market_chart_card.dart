import 'package:kerosene/core/localization/app_timezone.dart';
import 'package:kerosene/core/localization/app_timezone_scope.dart';
import 'package:kerosene/design_system/foundation/assets/icons/kerosene_icon.dart';
// architecture-allow-large-file: chart rendering, interaction, and fallback
// states share a stable widget contract and are deferred for extraction.
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:intl/intl.dart' as intl;
import 'package:kerosene/core/performance/app_interaction_busy.dart';
import 'package:kerosene/core/services/bitcoin_market_chart_service.dart';
import 'package:kerosene/features/home/presentation/providers/home_scroll_busy_provider.dart';
import 'package:kerosene/features/home/presentation/providers/home_bitcoin_market_chart_provider.dart';
import 'home_bitcoin_market_chart_motion.dart';
import '../design/home_market_change.dart';
import '../screens/home_screen_dependencies.dart';
import '../screens/home_screen_surface.dart';

class HomeBitcoinMarketChartCard extends ConsumerStatefulWidget {
  const HomeBitcoinMarketChartCard({super.key});

  @override
  ConsumerState<HomeBitcoinMarketChartCard> createState() =>
      _HomeBitcoinMarketChartCardState();
}

class _HomeBitcoinMarketChartCardState
    extends ConsumerState<HomeBitcoinMarketChartCard> {
  static const EdgeInsets _chartPadding = EdgeInsets.fromLTRB(46, 10, 8, 24);

  static const double _lineStrokeWidth = 1.8;

  int? _selectedIndex;
  DateTime? _lastSelectionHapticAt;
  BitcoinMarketChartSnapshot? _lastGoodSnapshot;
  Offset? _panStartLocal;
  bool _scrubbing = false;

  @override
  Widget build(BuildContext context) {
    final chartAsync = ref.watch(homeBitcoinMarketChartProvider);
    final selectedRange = ref.watch(homeBitcoinMarketChartRangeProvider);
    final customDays = ref.watch(homeBitcoinMarketChartCustomDaysProvider);

    ref.listen<BitcoinMarketChartRequest>(
      homeBitcoinMarketChartRequestProvider,
      (previous, next) {
        if (previous != null && previous != next && mounted) {
          setState(() => _selectedIndex = null);
        }
      },
    );

    ref.listen(homeBitcoinMarketChartProvider, (previous, next) {
      next.whenData((snapshot) {
        if (snapshot.points.isNotEmpty) {
          _lastGoodSnapshot = snapshot;
        }
      });
    });

    // Keep the current chart while a new range loads — never flash the mock loader.
    final activeRequest = ref.watch(homeBitcoinMarketChartRequestProvider);
    final snapshot = chartAsync.asData?.value ?? _lastGoodSnapshot;
    if (snapshot != null) {
      if (snapshot.points.isNotEmpty) {
        _lastGoodSnapshot = snapshot;
        final awaitingNewRange =
            !_sameChartSeries(snapshot.request, activeRequest);
        return _buildLoadedCard(
          context,
          snapshot: snapshot,
          selectedRange: selectedRange,
          customDays: customDays,
          awaitingNewRange: awaitingNewRange,
        );
      }
      return _buildEmptyCard(
        context,
        selectedRange: selectedRange,
        customDays: customDays,
      );
    }

    if (chartAsync.hasError) {
      return _buildErrorCard(
        context,
        selectedRange: selectedRange,
        customDays: customDays,
      );
    }

    // First open only — no previous series yet.
    return _buildLoadingCard(
      context,
      selectedRange: selectedRange,
      customDays: customDays,
    );
  }

  Widget _buildLoadedCard(
    BuildContext context, {
    required BitcoinMarketChartSnapshot snapshot,
    required BitcoinMarketChartRange selectedRange,
    required int? customDays,
    bool awaitingNewRange = false,
  }) {
    final timeZoneId = AppTimezoneScope.of(context);
    final points = snapshot.points;
    if (points.isEmpty) {
      return const SizedBox.shrink();
    }

    final selectedPoint = _selectedPoint(snapshot);
    final displayPoint =
        selectedPoint ?? (points.isNotEmpty ? points.last : null);
    final displayPrice = displayPoint?.price ?? snapshot.lastPrice;
    final money = ref.watch(moneyFormatConfigProvider);

    final firstPrice = points.isNotEmpty ? points.first.price : 0.0;
    final changePercent =
        firstPrice > 0 ? ((displayPrice - firstPrice) / firstPrice) * 100 : 0.0;
    final change = HomeMarketChange(changePercent);
    final trendColor = Theme.of(context).colorScheme.onSurface;
    final decimalComma =
        !MoneyDisplay.numberLocaleTag(money.locale).startsWith('en');
    final changeText =
        '${change.sign}${change.absoluteLabel(decimalComma: decimalComma)}%';

    // Stable shell key so range changes don't remount the whole card into loading.
    return _ChartCardShell(
      key: const ValueKey('btc-chart-shell'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(builder: (context, constraints) {
            final stacked = constraints.maxWidth < 260 ||
                MediaQuery.textScalerOf(context).scale(homeFontSize(14)) > 20;
            final badge = Text(
              '$changeText · ${snapshot.request.rangeLabel}',
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                fontFamily: AppTypography.numericFontFamily,
                fontFeatures: const [ui.FontFeature.tabularFigures()],
                fontSize: homeFontSize(11),
                fontWeight: FontWeight.w400,
              ),
            );
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Bitcoin',
                            style: TextStyle(
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant,
                              fontFamily: AppTypography.fontFamily,
                              fontSize: homeFontSize(14),
                              fontWeight: FontWeight.w400,
                            ),
                          ),
                          SizedBox(height: homeSize(2)),
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: HomeBitcoinPriceTicker(
                              price: displayPrice,
                              formatter: (value) => money.format(
                                amount: value,
                                currency: snapshot.request.quoteCurrency,
                                decimalPlaces: 2,
                              ),
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.onSurface,
                                fontFamily: AppTypography.numericFontFamily,
                                fontFeatures: const [
                                  ui.FontFeature.tabularFigures()
                                ],
                                fontSize: homeFontSize(24),
                                fontWeight: FontWeight.w600,
                                height: 1.1,
                                letterSpacing: -0.5,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (!stacked) ...[
                      SizedBox(width: homeSize(8)),
                      badge,
                    ],
                  ],
                ),
                if (stacked) ...[
                  SizedBox(height: homeSize(8)),
                  Align(alignment: Alignment.centerLeft, child: badge),
                ],
              ],
            );
          }),
          SizedBox(height: homeSize(14)),
          SizedBox(
            height: homeBitcoinChartHeight(context),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final size = Size(constraints.maxWidth, constraints.maxHeight);
                final padding = _chartPaddingFor(context, snapshot);
                final selectedX = _selectedX(snapshot, size, padding);
                final tooltipPrice = selectedPoint == null
                    ? null
                    : money.format(
                        amount: selectedPoint.price,
                        currency: snapshot.request.quoteCurrency,
                        decimalPlaces: 2);
                final tooltipTime = selectedPoint == null
                    ? null
                    : _tooltipTime(selectedPoint.time, snapshot.request.range,
                        timeZoneId: timeZoneId,
                        locale:
                            Localizations.localeOf(context).toLanguageTag());
                final tooltipWidth = tooltipPrice == null || tooltipTime == null
                    ? 0.0
                    : _tooltipWidth(
                        context, tooltipPrice, tooltipTime, size.width);
                // Single detector: pan = scrub; fast fling without scrub = cycle range.
                return Listener(
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: (event) {
                    _panStartLocal = event.localPosition;
                    _scrubbing = false;
                    _selectPoint(event.localPosition, size, snapshot, padding);
                  },
                  onPointerMove: (event) {
                    final start = _panStartLocal;
                    if (start != null &&
                        (event.localPosition - start).distance > 6) {
                      _scrubbing = true;
                    }
                    _selectPoint(event.localPosition, size, snapshot, padding);
                  },
                  onPointerUp: (_) {
                    _panStartLocal = null;
                  },
                  onPointerCancel: (_) {
                    _panStartLocal = null;
                    _scrubbing = false;
                  },
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onHorizontalDragEnd: (details) {
                      final v = details.primaryVelocity ?? 0;
                      // Fling to change range only when not scrubbing the series.
                      if (_scrubbing || v.abs() < 900) return;
                      HapticFeedback.selectionClick();
                      setState(() => _selectedIndex = null);
                      cycleHomeBitcoinChartRange(ref, forward: v < 0);
                    },
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned.fill(
                          child: RepaintBoundary(
                            child: TickerMode(
                              enabled: !ref.watch(homeScrollBusyProvider) &&
                                  !ref.watch(routeTransitionBusyProvider),
                              child: HomeBitcoinChartDrawOn(
                                seriesKey: Object.hash(
                                  snapshot.request.symbol,
                                  snapshot.request.rangeLabel,
                                  snapshot.request.customStart,
                                  points.length > 2
                                      ? points.first.timeMillis
                                      : 0,
                                ),
                                builder: (context, progress) {
                                  return CustomPaint(
                                    painter: _BitcoinMarketChartPainter(
                                      context: context,
                                      textScaler:
                                          MediaQuery.textScalerOf(context),
                                      snapshot: snapshot,
                                      selectedIndex:
                                          _safeSelectedIndex(snapshot),
                                      padding: padding,
                                      timeZoneId: timeZoneId,
                                      locale: Localizations.localeOf(context)
                                          .toLanguageTag(),
                                      lineColor: trendColor,
                                      drawProgress: progress,
                                      lineStrokeWidth: _lineStrokeWidth,
                                      labelColor: Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                                      backgroundColor:
                                          Theme.of(context).colorScheme.surface,
                                      priceLabelFormatter: (value) =>
                                          _compactPrice(
                                        value,
                                        snapshot.request.quoteCurrency,
                                      ),
                                      timeLabelFormatter: (time) => _timeLabel(
                                        time,
                                        snapshot.request.range,
                                        timeZoneId: timeZoneId,
                                        locale: Localizations.localeOf(context)
                                            .toLanguageTag(),
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                        ),
                        if (awaitingNewRange)
                          Positioned(
                            right: homeSize(8),
                            top: homeSize(4),
                            child: SizedBox(
                              width: homeSize(12),
                              height: homeSize(12),
                              child: CircularProgressIndicator(
                                strokeWidth: 1.5,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurface
                                    .withValues(alpha: 0.35),
                              ),
                            ),
                          ),
                        if (selectedPoint != null && selectedX != null)
                          Positioned(
                            left: _tooltipLeft(
                                selectedX, size.width, tooltipWidth),
                            width: tooltipWidth,
                            top: 0,
                            child: _ChartTooltip(
                              price: tooltipPrice!,
                              time: tooltipTime!,
                              accent: trendColor,
                            ),
                          ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
          SizedBox(height: homeSize(14)),
          _RangeSelector(
            selectedRange: selectedRange,
            customDays: customDays,
            accent: trendColor,
            onCustomTap: () => _openCustomDaysSheet(context),
          ),
        ],
      ),
    );
  }

  Widget _buildLoadingCard(
    BuildContext context, {
    required BitcoinMarketChartRange selectedRange,
    required int? customDays,
  }) {
    return _ChartCardShell(
      key: ValueKey('btc-chart-loading-${selectedRange.label}'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    HomeSkeletonBox(width: homeSize(82), height: homeSize(12)),
                    SizedBox(height: homeSize(10)),
                    HomeSkeletonBox(width: homeSize(188), height: homeSize(28)),
                  ],
                ),
              ),
              HomeSkeletonBox(width: homeSize(74), height: homeSize(24)),
            ],
          ),
          SizedBox(height: homeSize(18)),
          SizedBox(
            height: homeBitcoinChartHeight(context),
            child: HomeBitcoinChartAmbientPulse(
              child: CustomPaint(
                painter: _BitcoinLoadingChartPainter(
                  padding: _chartPadding,
                  lineColor: Theme.of(context)
                      .colorScheme
                      .onSurface
                      .withValues(alpha: 0.4),
                  gridColor: Theme.of(context).dividerColor,
                ),
              ),
            ),
          ),
          SizedBox(height: homeSize(14)),
          _RangeSelector(
            selectedRange: selectedRange,
            customDays: customDays,
            accent: Theme.of(context).colorScheme.onSurface,
            onCustomTap: () => _openCustomDaysSheet(context),
          ),
        ],
      ),
    );
  }

  Widget _buildErrorCard(
    BuildContext context, {
    required BitcoinMarketChartRange selectedRange,
    required int? customDays,
  }) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        HapticFeedback.selectionClick();
        ref.invalidate(homeBitcoinMarketChartProvider);
      },
      child: _ChartCardShell(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Bitcoin',
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurface,
                fontFamily: AppTypography.fontFamily,
                fontSize: homeFontSize(15),
                fontWeight: FontWeight.w700,
              ),
            ),
            SizedBox(height: homeSize(22)),
            Container(
              height: homeBitcoinChartHeight(context),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: Theme.of(context).scaffoldBackgroundColor,
                borderRadius: BorderRadius.circular(homeSize(12)),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    context.tr.homeChartUnavailable,
                    style: TextStyle(
                      color: Theme.of(context)
                          .colorScheme
                          .onSurface
                          .withValues(alpha: 0.84),
                      fontFamily: AppTypography.fontFamily,
                      fontSize: homeFontSize(14),
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  SizedBox(height: homeSize(6)),
                  Text(
                    context.tr.homeChartRetry,
                    style: TextStyle(
                      color: Theme.of(context)
                          .colorScheme
                          .onSurface
                          .withValues(alpha: 0.46),
                      fontFamily: AppTypography.fontFamily,
                      fontSize: homeFontSize(12),
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
            SizedBox(height: homeSize(14)),
            _RangeSelector(
              selectedRange: selectedRange,
              customDays: customDays,
              accent: Theme.of(context)
                  .colorScheme
                  .onSurface
                  .withValues(alpha: 0.54),
              onCustomTap: () => _openCustomDaysSheet(context),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyCard(
    BuildContext context, {
    required BitcoinMarketChartRange selectedRange,
    required int? customDays,
  }) {
    return _ChartCardShell(
      key: ValueKey('btc-chart-empty-${selectedRange.label}'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _ChartStateHeading(
            icon: KeroseneIcons.bitcoin,
            title: 'Bitcoin',
            subtitle: context.tr.homeChartNoDataForPeriod,
          ),
          SizedBox(height: homeSize(14)),
          Container(
            height: homeBitcoinChartHeight(context),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: Theme.of(context)
                  .colorScheme
                  .onSurface
                  .withValues(alpha: 0.035),
              borderRadius: BorderRadius.circular(homeSize(12)),
            ),
            child: OutlinedButton.icon(
              onPressed: () {
                HapticFeedback.selectionClick();
                ref.invalidate(homeBitcoinMarketChartProvider);
              },
              icon: KeroseneIcon(KeroseneIcons.refresh, size: homeSize(17)),
              label: Text(context.tr.homeChartRetry),
            ),
          ),
          SizedBox(height: homeSize(14)),
          _RangeSelector(
            selectedRange: selectedRange,
            customDays: customDays,
            accent: Theme.of(context).colorScheme.onSurfaceVariant,
            onCustomTap: () => _openCustomDaysSheet(context),
          ),
        ],
      ),
    );
  }

  Future<void> _openCustomDaysSheet(BuildContext context) async {
    final current = ref.read(homeBitcoinMarketChartCustomDaysProvider) ?? 90;
    final picked = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(homeSize(16))),
      ),
      builder: (context) {
        return _CustomDaysSheet(initialDays: current.clamp(2, 730));
      },
    );
    if (picked == null || !mounted) return;
    HapticFeedback.selectionClick();
    ref.read(homeBitcoinMarketChartCustomDaysProvider.notifier).state = picked;
    // Align preset chip to nearest window for label consistency.
    ref.read(homeBitcoinMarketChartRangeProvider.notifier).state = picked <= 3
        ? BitcoinMarketChartRange.threeDays
        : picked <= 7
            ? BitcoinMarketChartRange.oneWeek
            : picked <= 31
                ? BitcoinMarketChartRange.oneMonth
                : picked <= 90
                    ? BitcoinMarketChartRange.ninetyDays
                    : picked <= 366
                        ? BitcoinMarketChartRange.oneYear
                        : BitcoinMarketChartRange.all;
  }

  BitcoinMarketChartPoint? _selectedPoint(BitcoinMarketChartSnapshot snapshot) {
    final index = _safeSelectedIndex(snapshot);
    if (index == null) return null;
    return snapshot.points[index];
  }

  int? _safeSelectedIndex(BitcoinMarketChartSnapshot snapshot) {
    final selected = _selectedIndex;
    if (selected == null || snapshot.points.isEmpty) return null;
    return selected.clamp(0, snapshot.points.length - 1).toInt();
  }

  EdgeInsets _chartPaddingFor(
      BuildContext context, BitcoinMarketChartSnapshot snapshot) {
    final scaler = MediaQuery.textScalerOf(context);
    var left = _chartPadding.left;
    for (final value in _chartPriceValues(snapshot)) {
      final painter = TextPainter(
          text: TextSpan(
              text: _compactPrice(value, snapshot.request.quoteCurrency),
              style: _chartAxisLabelStyle.copyWith(fontSize: 9)),
          textDirection: TextDirection.ltr,
          textScaler: scaler,
          maxLines: 1)
        ..layout();
      left = math.max(left, painter.width.ceilToDouble() + 8);
      painter.dispose();
    }
    final timePainter = TextPainter(
        text: const TextSpan(text: '00:00', style: _chartAxisLabelStyle),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
        maxLines: 1)
      ..layout();
    final bottom = math.max(_chartPadding.bottom, timePainter.height + 6);
    timePainter.dispose();
    return EdgeInsets.fromLTRB(
        left, _chartPadding.top, _chartPadding.right, bottom);
  }

  void _selectPoint(
    Offset localPosition,
    Size size,
    BitcoinMarketChartSnapshot snapshot,
    EdgeInsets padding,
  ) {
    if (snapshot.points.isEmpty) return;
    final plotWidth = size.width - padding.left - padding.right;
    if (plotWidth <= 0) return;
    // Allow scrubbing slightly outside the plot horizontally (easier drag).
    final raw = (localPosition.dx - padding.left) / plotWidth;
    final normalized = raw.clamp(0.0, 1.0).toDouble();
    final nextIndex = (normalized * (snapshot.points.length - 1)).round();
    if (_selectedIndex != nextIndex) {
      _selectionHaptic();
      setState(() => _selectedIndex = nextIndex);
    } else if (_selectedIndex == null) {
      setState(() => _selectedIndex = nextIndex);
    }
  }

  void _selectionHaptic() {
    final now = DateTime.now();
    final last = _lastSelectionHapticAt;
    if (last != null && now.difference(last).inMilliseconds < 48) return;
    _lastSelectionHapticAt = now;
    HapticFeedback.selectionClick();
  }

  double? _selectedX(
      BitcoinMarketChartSnapshot snapshot, Size size, EdgeInsets padding) {
    final index = _safeSelectedIndex(snapshot);
    if (index == null || snapshot.points.length < 2) return null;
    final plotWidth = size.width - padding.left - padding.right;
    if (plotWidth <= 0) return null;
    return padding.left + (index / (snapshot.points.length - 1)) * plotWidth;
  }

  double _tooltipWidth(
      BuildContext context, String price, String time, double width) {
    var preferred = 132.0;
    for (final (text, style) in [
      (price, _ChartTooltip.priceStyle),
      (time, _ChartTooltip.timeStyle),
    ]) {
      final painter = TextPainter(
          text: TextSpan(text: text, style: style),
          textDirection: TextDirection.ltr,
          textScaler: MediaQuery.textScalerOf(context))
        ..layout();
      preferred =
          math.max(preferred, painter.width.ceilToDouble() + homeSize(20));
      painter.dispose();
    }
    return math.min(width, preferred);
  }

  double _tooltipLeft(double selectedX, double width, double tooltipWidth) {
    return (selectedX - tooltipWidth / 2)
        .clamp(
          0.0,
          math.max(0.0, width - tooltipWidth),
        )
        .toDouble();
  }

  /// Ignore [degraded] flag — service may downgrade limits without a UI wait.
  bool _sameChartSeries(
    BitcoinMarketChartRequest a,
    BitcoinMarketChartRequest b,
  ) {
    return a.symbol == b.symbol &&
        a.quoteCurrency == b.quoteCurrency &&
        a.range == b.range &&
        a.customStart == b.customStart &&
        a.customEnd == b.customEnd;
  }
}

class _ChartCardShell extends StatelessWidget {
  final Widget child;
  const _ChartCardShell({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        borderRadius: BorderRadius.circular(homeSize(HomeRadius.card)),
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(vertical: homeSize(10)),
        child: child,
      ),
    );
  }
}

class _ChartStateHeading extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;

  const _ChartStateHeading({
    required this.icon,
    required this.title,
    required this.subtitle,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        KeroseneIcon(icon,
            color: Theme.of(context).colorScheme.onSurface, size: homeSize(20)),
        SizedBox(width: homeSize(10)),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurface,
                  fontFamily: AppTypography.fontFamily,
                  fontSize: homeFontSize(15),
                  fontWeight: FontWeight.w700,
                ),
              ),
              SizedBox(height: homeSize(2)),
              Text(
                subtitle,
                style: TextStyle(
                  color: Theme.of(context)
                      .colorScheme
                      .onSurfaceVariant
                      .withValues(alpha: 0.78),
                  fontFamily: AppTypography.fontFamily,
                  fontSize: homeFontSize(12),
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _RangeSelector extends ConsumerWidget {
  final BitcoinMarketChartRange selectedRange;
  final int? customDays;
  final Color accent;
  final VoidCallback onCustomTap;

  const _RangeSelector({
    required this.selectedRange,
    required this.customDays,
    required this.accent,
    required this.onCustomTap,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Horizontal chips — segment control track container.
    final presets = BitcoinMarketChartRange.values;
    return Container(
      height: math.max(
          homeSize(54),
          MediaQuery.textScalerOf(context).scale(homeFontSize(11)) * 1.5 +
              homeSize(20)),
      padding: EdgeInsets.all(homeSize(3)),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(homeSize(10)),
      ),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: presets.length + 1,
        separatorBuilder: (_, __) => SizedBox(width: homeSize(2)),
        itemBuilder: (context, index) {
          if (index == presets.length) {
            final selected = customDays != null;
            return _RangeChip(
              label: customDays != null
                  ? '${customDays}D'
                  : context.tr.homeChartCustom,
              selected: selected,
              accent: accent,
              onTap: onCustomTap,
            );
          }
          final range = presets[index];
          final selected = customDays == null && range == selectedRange;
          return _RangeChip(
            label: range.label,
            selected: selected,
            accent: accent,
            onTap: () {
              HapticFeedback.selectionClick();
              ref
                  .read(homeBitcoinMarketChartCustomDaysProvider.notifier)
                  .state = null;
              ref.read(homeBitcoinMarketChartRangeProvider.notifier).state =
                  range;
            },
          );
        },
      ),
    );
  }
}

class _RangeChip extends StatelessWidget {
  final String label;
  final bool selected;
  final Color accent;
  final VoidCallback onTap;

  const _RangeChip({
    required this.label,
    required this.selected,
    required this.accent,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final surface = HomeSurfaceTheme.of(context);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(homeSize(7)),
        child: AnimatedContainer(
          duration: KeroseneMotion.duration(context, KeroseneMotion.fast),
          padding: EdgeInsets.symmetric(
            horizontal: homeSize(12),
            vertical: homeSize(6),
          ),
          decoration: BoxDecoration(
            color: selected ? surface.card : Colors.transparent,
            borderRadius: BorderRadius.circular(homeSize(7)),
            border: Border.all(
              color: selected ? surface.surfaceBorder : Colors.transparent,
            ),
          ),
          child: Center(
            child: Text(
              label,
              style: TextStyle(
                color: selected
                    ? surface.textPrimary
                    : Theme.of(context)
                        .colorScheme
                        .onSurface
                        .withValues(alpha: 0.45),
                fontFamily: AppTypography.fontFamily,
                fontSize: homeFontSize(11),
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                letterSpacing: 0.3,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CustomDaysSheet extends StatefulWidget {
  final int initialDays;
  const _CustomDaysSheet({required this.initialDays});

  @override
  State<_CustomDaysSheet> createState() => _CustomDaysSheetState();
}

class _CustomDaysSheetState extends State<_CustomDaysSheet> {
  late double _days;

  @override
  void initState() {
    super.initState();
    _days = widget.initialDays.toDouble();
  }

  @override
  Widget build(BuildContext context) {
    final days = _days.round().clamp(2, 730);
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          homeSize(20),
          homeSize(16),
          homeSize(20),
          homeSize(20),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              context.tr.homeChartCustomPeriod,
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurface,
                fontFamily: AppTypography.fontFamily,
                fontSize: homeFontSize(16),
                fontWeight: FontWeight.w700,
              ),
            ),
            SizedBox(height: homeSize(8)),
            Text(
              context.tr.homeChartLastNDays(days),
              style: TextStyle(
                color: Theme.of(context)
                    .colorScheme
                    .onSurface
                    .withValues(alpha: 0.7),
                fontFamily: AppTypography.numericFontFamily,
                fontFeatures: const [ui.FontFeature.tabularFigures()],
                fontSize: homeFontSize(14),
              ),
            ),
            Slider(
              value: _days.clamp(2, 730),
              min: 2,
              max: 730,
              divisions: 145,
              activeColor: Theme.of(context).colorScheme.onSurface,
              onChanged: (v) => setState(() => _days = v),
            ),
            Wrap(
              spacing: homeSize(8),
              children: [
                for (final d in const [7, 30, 90, 180, 365])
                  ActionChip(
                    label: Text('${d}d'),
                    onPressed: () => setState(() => _days = d.toDouble()),
                  ),
              ],
            ),
            SizedBox(height: homeSize(12)),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(days),
              child: Text(context.tr.homeChartApply),
            ),
          ],
        ),
      ),
    );
  }
}

class _ChartTooltip extends StatelessWidget {
  static TextStyle get priceStyle => TextStyle(
      fontFamily: AppTypography.numericFontFamily,
      fontFeatures: const [ui.FontFeature.tabularFigures()],
      fontSize: homeFontSize(12),
      fontWeight: FontWeight.w700,
      height: 1.1);
  static TextStyle get timeStyle => TextStyle(
      fontFamily: AppTypography.numericFontFamily,
      fontFeatures: const [ui.FontFeature.tabularFigures()],
      fontSize: homeFontSize(10),
      fontWeight: FontWeight.w500,
      height: 1.1);
  final String price;
  final String time;
  final Color accent;

  const _ChartTooltip({
    required this.price,
    required this.time,
    required this.accent,
  });

  @override
  Widget build(BuildContext context) {
    final surface = HomeSurfaceTheme.of(context);
    return Container(
      decoration: BoxDecoration(
        color: surface.card,
        borderRadius: BorderRadius.circular(homeSize(8)),
        border: Border.all(
          color: surface.surfaceBorder,
          width: 1,
        ),
      ),
      padding: EdgeInsets.symmetric(
        horizontal: homeSize(10),
        vertical: homeSize(6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            price,
            style: priceStyle.copyWith(color: surface.textPrimary),
          ),
          SizedBox(height: homeSize(2)),
          Text(
            time,
            style: timeStyle.copyWith(color: surface.textMuted),
          ),
        ],
      ),
    );
  }
}

class _BitcoinMarketChartPainter extends CustomPainter {
  final BitcoinMarketChartSnapshot snapshot;
  final int? selectedIndex;
  final EdgeInsets padding;
  final Color lineColor;
  final double drawProgress;
  final double lineStrokeWidth;
  final Color labelColor;
  final Color backgroundColor;
  final String Function(double value) priceLabelFormatter;
  final String Function(DateTime time) timeLabelFormatter;
  final BuildContext context;
  final TextScaler textScaler;
  final String? timeZoneId;
  final String locale;

  const _BitcoinMarketChartPainter({
    required this.snapshot,
    required this.selectedIndex,
    required this.padding,
    required this.lineColor,
    required this.drawProgress,
    required this.lineStrokeWidth,
    required this.labelColor,
    required this.backgroundColor,
    required this.context,
    required this.textScaler,
    required this.timeZoneId,
    required this.locale,
    required this.priceLabelFormatter,
    required this.timeLabelFormatter,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final points = snapshot.points;
    final plotRect = Rect.fromLTWH(
      padding.left,
      padding.top,
      math.max(0, size.width - padding.left - padding.right),
      math.max(0, size.height - padding.top - padding.bottom),
    );
    if (plotRect.width <= 0 || plotRect.height <= 0) return;

    final prices = _chartPriceValues(snapshot);
    final top = prices.first;
    final bottom = prices.last;
    final adjustedSpread = math.max(0.01, top - bottom);

    // Labels keep the scale explicit without adding a noisy grid.
    _drawLabels(canvas, size, plotRect, bottom, top);
    if (points.length < 2) return;

    final offsets = <Offset>[
      for (var index = 0; index < points.length; index++)
        Offset(
          plotRect.left + (index / (points.length - 1)) * plotRect.width,
          plotRect.top +
              ((top - points[index].price) / adjustedSpread) * plotRect.height,
        ),
    ];

    final path = _curvedPath(offsets);
    final metrics = path.computeMetrics().toList();
    if (metrics.isEmpty) return;

    final totalLen = metrics.fold<double>(0, (sum, m) => sum + m.length);
    final visibleLen = totalLen * drawProgress.clamp(0.0, 1.0);

    final extract = _extractPath(metrics, visibleLen);
    if (extract != null) {
      canvas.drawPath(
        extract,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = lineStrokeWidth
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..color = lineColor
          ..isAntiAlias = true,
      );
    }

    final selected = selectedIndex;
    if (selected != null &&
        selected >= 0 &&
        selected < offsets.length &&
        drawProgress > 0.92) {
      _drawSelection(canvas, plotRect, offsets[selected], lineColor);
    }
  }

  Path? _extractPath(List<ui.PathMetric> metrics, double length) {
    if (length <= 0) return null;
    final out = Path();
    var remaining = length;
    for (final metric in metrics) {
      if (remaining <= 0) break;
      final take = math.min(remaining, metric.length);
      out.addPath(metric.extractPath(0, take), Offset.zero);
      remaining -= take;
    }
    return out;
  }

  void _drawLabels(
    Canvas canvas,
    Size size,
    Rect plotRect,
    double bottom,
    double top,
  ) {
    final labelStyle = _chartAxisLabelStyle.copyWith(color: labelColor);

    final timeStyle =
        labelStyle.copyWith(color: labelColor.withValues(alpha: 0.82));
    final priceStyle = labelStyle.copyWith(
      color: labelColor.withValues(alpha: 0.9),
      fontSize: 9,
    );
    final priceValues = [top, (top + bottom) / 2, bottom];
    for (var index = 0; index < priceValues.length; index++) {
      final painter = TextPainter(
        textScaler: textScaler,
        text: TextSpan(
          text: priceLabelFormatter(priceValues[index]),
          style: priceStyle,
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
      final y = plotRect.top + index * plotRect.height / 2;
      painter.paint(
        canvas,
        Offset(
          math.max(0, plotRect.left - painter.width - 8),
          (y - painter.height / 2)
              .clamp(0.0, size.height - painter.height)
              .toDouble(),
        ),
      );
    }
    final labels = _timeLabels(plotRect.width);
    final displayedTimes = <String>{};
    double? previousRight;
    for (final item in labels) {
      final text = timeLabelFormatter(item.time);
      if (!displayedTimes.add(text)) continue;
      final painter = TextPainter(
        textScaler: textScaler,
        text: TextSpan(text: text, style: timeStyle),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
      if (painter.width > plotRect.width) continue;
      final x = plotRect.left + item.position * plotRect.width;
      final left = (x - painter.width / 2)
          .clamp(plotRect.left, plotRect.right - painter.width)
          .toDouble();
      if (previousRight != null && left < previousRight + 6) continue;
      painter.paint(
        canvas,
        Offset(
          left,
          size.height - painter.height,
        ),
      );
      previousRight = left + painter.width;
    }
  }

  List<_ChartTimeLabel> _timeLabels(double width) {
    final points = snapshot.points;
    if (points.isEmpty) return const [];
    if (points.length == 1) {
      return [_ChartTimeLabel(position: 0, time: points.first.time)];
    }
    final count = math.min(points.length, (width / 92).clamp(2, 6).round());
    return [
      for (var index = 0; index < count; index++)
        _ChartTimeLabel(
          position: index / math.max(1, count - 1),
          time: points[((index / math.max(1, count - 1)) * (points.length - 1))
                  .round()]
              .time,
        ),
    ];
  }

  void _drawSelection(
    Canvas canvas,
    Rect plotRect,
    Offset offset,
    Color accent,
  ) {
    final selectionPaint = Paint()
      ..color = Theme.of(context).colorScheme.onSurface.withValues(alpha: 0.18)
      ..strokeWidth = 1.0;

    const dashWidth = 4.0;
    const dashSpace = 3.0;
    var startY = plotRect.top;
    while (startY < plotRect.bottom) {
      canvas.drawLine(
        Offset(offset.dx, startY),
        Offset(offset.dx, math.min(startY + dashWidth, plotRect.bottom)),
        selectionPaint,
      );
      startY += dashWidth + dashSpace;
    }

    final haloPaint = Paint()
      ..color = accent.withValues(alpha: 0.22)
      ..style = PaintingStyle.fill;
    canvas.drawCircle(offset, 10.0, haloPaint);

    final outerRing = Paint()
      ..color = backgroundColor
      ..style = PaintingStyle.fill;
    canvas.drawCircle(offset, 6.0, outerRing);

    final borderRing = Paint()
      ..color = Theme.of(context).colorScheme.onSurface
      ..style = PaintingStyle.fill;
    canvas.drawCircle(offset, 4.2, borderRing);

    final innerCore = Paint()
      ..color = accent
      ..style = PaintingStyle.fill;
    canvas.drawCircle(offset, 2.6, innerCore);
  }

  Path _curvedPath(List<Offset> offsets) {
    if (offsets.length < 2) return Path();
    final path = Path()..moveTo(offsets.first.dx, offsets.first.dy);
    if (offsets.length == 2) {
      path.lineTo(offsets[1].dx, offsets[1].dy);
      return path;
    }
    for (var i = 0; i < offsets.length - 1; i++) {
      final p0 = i > 0 ? offsets[i - 1] : offsets[i];
      final p1 = offsets[i];
      final p2 = offsets[i + 1];
      final p3 = i < offsets.length - 2 ? offsets[i + 2] : p2;

      final cp1x = p1.dx + (p2.dx - p0.dx) / 6;
      final cp1y = p1.dy + (p2.dy - p0.dy) / 6;
      final cp2x = p2.dx - (p3.dx - p1.dx) / 6;
      final cp2y = p2.dy - (p3.dy - p1.dy) / 6;

      path.cubicTo(cp1x, cp1y, cp2x, cp2y, p2.dx, p2.dy);
    }
    return path;
  }

  @override
  bool shouldRepaint(covariant _BitcoinMarketChartPainter oldDelegate) {
    return oldDelegate.textScaler != textScaler ||
        oldDelegate.padding != padding ||
        oldDelegate.timeZoneId != timeZoneId ||
        oldDelegate.locale != locale ||
        oldDelegate.snapshot != snapshot ||
        oldDelegate.selectedIndex != selectedIndex ||
        oldDelegate.lineColor != lineColor ||
        oldDelegate.drawProgress != drawProgress ||
        oldDelegate.lineStrokeWidth != lineStrokeWidth ||
        oldDelegate.labelColor != labelColor;
  }
}

class _BitcoinLoadingChartPainter extends CustomPainter {
  final EdgeInsets padding;
  final Color lineColor;
  final Color gridColor;

  const _BitcoinLoadingChartPainter({
    required this.padding,
    required this.lineColor,
    required this.gridColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final plotRect = Rect.fromLTWH(
      padding.left,
      padding.top,
      math.max(0, size.width - padding.left - padding.right),
      math.max(0, size.height - padding.top - padding.bottom),
    );
    final path = Path()
      ..moveTo(plotRect.left, plotRect.bottom - plotRect.height * 0.24)
      ..cubicTo(
        plotRect.left + plotRect.width * 0.18,
        plotRect.bottom - plotRect.height * 0.10,
        plotRect.left + plotRect.width * 0.30,
        plotRect.top + plotRect.height * 0.68,
        plotRect.left + plotRect.width * 0.44,
        plotRect.top + plotRect.height * 0.48,
      )
      ..cubicTo(
        plotRect.left + plotRect.width * 0.58,
        plotRect.top + plotRect.height * 0.28,
        plotRect.left + plotRect.width * 0.70,
        plotRect.top + plotRect.height * 0.34,
        plotRect.left + plotRect.width * 0.82,
        plotRect.top + plotRect.height * 0.22,
      );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.2
        ..strokeCap = StrokeCap.round
        ..color = lineColor,
    );
  }

  @override
  bool shouldRepaint(covariant _BitcoinLoadingChartPainter oldDelegate) {
    return oldDelegate.lineColor != lineColor ||
        oldDelegate.gridColor != gridColor;
  }
}

class _ChartTimeLabel {
  final double position;
  final DateTime time;
  const _ChartTimeLabel({required this.position, required this.time});
}

const _chartAxisLabelStyle = TextStyle(
    fontFamily: AppTypography.numericFontFamily,
    fontFeatures: [ui.FontFeature.tabularFigures()],
    fontSize: 10,
    fontWeight: FontWeight.w500);

List<double> _chartPriceValues(BitcoinMarketChartSnapshot snapshot) {
  final high = snapshot.highPrice;
  final low = snapshot.lowPrice;
  final spread = math.max(0.01, high - low);
  final top = high + spread * 0.06;
  final bottom = low - spread * 0.06;
  return [top, (top + bottom) / 2, bottom];
}

String _compactPrice(double value, Currency currency) {
  final symbol = MoneyDisplay.tickerSymbolFor(currency);
  final absValue = value.abs();
  if (absValue >= 1000000) {
    return '$symbol ${(value / 1000000).toStringAsFixed(1)}M';
  }
  if (absValue >= 1000) {
    return '$symbol ${(value / 1000).toStringAsFixed(0)}k';
  }
  return '$symbol ${value.toStringAsFixed(0)}';
}

String _timeLabel(
  DateTime time,
  BitcoinMarketChartRange range, {
  String? locale,
  String? timeZoneId,
}) {
  time = AppTimezone.convert(time, timeZoneId: timeZoneId);
  final loc = locale;
  switch (range) {
    case BitcoinMarketChartRange.oneDay:
    case BitcoinMarketChartRange.threeDays:
      return intl.DateFormat('HH:mm', loc).format(time);
    case BitcoinMarketChartRange.oneWeek:
    case BitcoinMarketChartRange.oneMonth:
    case BitcoinMarketChartRange.ninetyDays:
      return intl.DateFormat('dd/MM', loc).format(time);
    case BitcoinMarketChartRange.oneYear:
      return intl.DateFormat('MMM', loc).format(time);
    case BitcoinMarketChartRange.all:
      return intl.DateFormat('yyyy', loc).format(time);
  }
}

String _tooltipTime(
  DateTime time,
  BitcoinMarketChartRange range, {
  String? locale,
  String? timeZoneId,
}) {
  time = AppTimezone.convert(time, timeZoneId: timeZoneId);
  final loc = locale;
  switch (range) {
    case BitcoinMarketChartRange.oneDay:
    case BitcoinMarketChartRange.threeDays:
      return intl.DateFormat('dd/MM HH:mm', loc).format(time);
    case BitcoinMarketChartRange.oneWeek:
    case BitcoinMarketChartRange.oneMonth:
    case BitcoinMarketChartRange.ninetyDays:
      return intl.DateFormat('dd/MM HH:mm', loc).format(time);
    case BitcoinMarketChartRange.oneYear:
      return intl.DateFormat('dd/MM/yyyy', loc).format(time);
    case BitcoinMarketChartRange.all:
      return intl.DateFormat('MM/yyyy', loc).format(time);
  }
}

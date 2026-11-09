// architecture-allow-large-file: transaction providers coordinate pagination,
// authorization, and retry DI contracts in one compatibility boundary.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import 'package:kerosene/app/network/api_client_provider.dart';
import 'package:kerosene/core/config/app_config.dart';
import 'package:kerosene/core/errors/exceptions.dart';
import 'package:kerosene/core/errors/failures.dart';
import 'package:kerosene/core/security/device_credential_capabilities.dart';
import 'package:kerosene/core/security/device_credential_enroll_policy.dart';
import 'package:kerosene/core/security/financial_payment_challenge.dart';
import 'package:kerosene/app/security/local_transaction_history_store.dart';
import 'package:kerosene/core/services/device_key_service.dart';
import 'package:kerosene/core/services/passkey_service.dart';
import 'package:kerosene/core/services/sovereign_auth_service.dart';
import 'package:kerosene/core/telemetry/device_credential_telemetry.dart';
import 'package:kerosene/core/telemetry/ledger_telemetry.dart';
import 'package:kerosene/features/auth/controller/auth_controller.dart'
    show authControllerProvider, sessionStorageScopeProvider;
import 'package:kerosene/features/auth/controller/auth_providers.dart'
    show authRepositoryProvider;
import 'package:kerosene/features/auth/presentation/state/auth_state.dart';
import 'package:kerosene/features/ledger/domain/local_ledger_sync.dart';
import 'package:kerosene/features/ledger/domain/transaction_ledger_adapter.dart';
import 'package:kerosene/app/storage/activity_archive_store.dart';
import 'package:kerosene/features/movement/data/entities/transaction.dart';
import 'package:kerosene/features/movement/data/repositories/transaction_repository.dart';
import 'package:kerosene/features/movement/data/entities/fee_estimate.dart';
import 'package:kerosene/features/movement/data/entities/tx_status.dart';
import 'package:kerosene/features/movement/data/entities/deposit.dart';
import 'package:kerosene/features/movement/data/entities/external_transfer.dart';
import 'package:kerosene/features/movement/data/entities/payment_link.dart';
import 'package:kerosene/features/movement/data/entities/wallet_network_address.dart';
import 'package:kerosene/features/security/domain/entities/passkey_action_required.dart';
import 'package:kerosene/features/financial_accounts/presentation/providers/wallet_provider.dart'
    show ledgerRepositoryProvider, walletProvider;
import 'package:kerosene/features/financial_accounts/presentation/state/wallet_state.dart';
import 'package:kerosene/features/movement/providers/transaction_data_providers.dart';
export 'package:kerosene/features/movement/providers/transaction_data_providers.dart';

const _paymentLinkSelfPayException = ValidationException(
  message: 'You cannot pay a link created by yourself.',
  errorCode: 'LEDGER_009',
);

/// Post money-move refresh without importing financial_refresh (cycle-safe).
///
/// Must not block the authorize / send UI: wallet + history fetches over Tor can
/// take many seconds after the money-move API already succeeded.
Future<void> _refreshAfterMoneyMoved(Ref ref) async {
  ref.read(transactionHistoryCursorProvider.notifier).reset();
  ref.read(transactionHistoryForceFullProvider.notifier).arm();
  invalidateTransactionHistoryProjection(ref);
  ref.invalidate(depositsProvider);
  ref.invalidate(depositBalanceProvider);
  ref.invalidate(paymentLinksProvider);
  ref.invalidate(externalTransfersProvider);
  // Fire-and-forget: return as soon as providers are invalidated.
  unawaited(
    Future.wait<void>([
      ref
          .read(walletProvider.notifier)
          .refresh()
          .then((_) {}, onError: (_, __) {}),
      ref
          .read(transactionHistoryProvider.future)
          .then((_) {}, onError: (_, __) {}),
    ]),
  );
}

// ==================== Filter Logic ====================

enum TransactionFilter {
  all('Tudo'),
  send('Enviadas'),
  receive('Recebidas');

  final String label;
  const TransactionFilter(this.label);
}

class TransactionFilterNotifier extends Notifier<TransactionFilter> {
  @override
  TransactionFilter build() => TransactionFilter.all;

  void updateFilter(TransactionFilter filter) => state = filter;
}

final transactionFilterProvider =
    NotifierProvider<TransactionFilterNotifier, TransactionFilter>(
        TransactionFilterNotifier.new);

final walletNetworkProfileProvider =
    FutureProvider.family<WalletNetworkAddress, String>(
        (ref, walletName) async {
  final repo = ref.watch(transactionRepositoryProvider);
  return repo.getWalletNetworkProfile(walletName: walletName);
});

List<Transaction> _mergeExternalHistory({
  required List<Transaction> kfeTransactions,
  required List<ExternalTransfer> externalTransfers,
  required List<PaymentLink> paymentLinks,
}) {
  // Primary source of truth: live /kfe/transactions.
  // Do NOT re-inject dashboard "external transfers" — those are the same KFE
  // rows re-parsed from recentStatement (often with fake confs=6 and wrong ids),
  // which scrambled home order, filters, and details for years.
  final withKfe = TransactionLedgerAdapter.mergeTransactionLists(
    localRows: const [],
    remoteRows: kfeTransactions,
  );

  // Only payment-links with real movement (not open quotes / expired shells).
  final linkRows = paymentLinks
      .where(
        (l) =>
            l.isPaid ||
            l.isCompleted ||
            l.hasObservedOnchainPayment ||
            l.isValidatingSettlement,
      )
      .map((l) => l.toTransaction())
      .toList(growable: false);

  // Keep non-KFE external transfers only when they add a new id not already in KFE
  // (legacy providers). Prefer KFE UUID rows over statement-shaped duplicates.
  final kfeIds = <String>{
    for (final t in withKfe)
      if (t.id.trim().isNotEmpty) t.id.trim().toLowerCase(),
  };
  final kfeRefs = <String>{};
  for (final t in withKfe) {
    final txid = (t.blockchainTxid ?? '').trim().toLowerCase();
    if (txid.isNotEmpty) kfeRefs.add(txid);
    final ph = (t.paymentHash ?? '').trim().toLowerCase();
    if (ph.isNotEmpty) kfeRefs.add(ph);
  }
  final uniqueExternal =
      externalTransfers.map((t) => t.toTransaction()).where((t) {
    final id = t.id.trim().toLowerCase();
    if (id.isNotEmpty && kfeIds.contains(id)) return false;
    final txid = (t.blockchainTxid ?? '').trim().toLowerCase();
    if (txid.isNotEmpty && kfeRefs.contains(txid)) return false;
    final ph = (t.paymentHash ?? '').trim().toLowerCase();
    if (ph.isNotEmpty && kfeRefs.contains(ph)) return false;
    // Drop dashboard-mirrored KFE rows (provider KFE + UUID id style).
    if ((t.provider ?? '').toUpperCase() == 'KFE') return false;
    return true;
  }).toList(growable: false);

  final extras = <Transaction>[...uniqueExternal, ...linkRows];
  final merged = extras.isEmpty
      ? withKfe
      : TransactionLedgerAdapter.mergeTransactionLists(
          localRows: withKfe,
          remoteRows: extras,
        );
  final deduped = TransactionLedgerAdapter.dedupePaymentLinkOverlays(merged);
  // Sort by event time (createdAt), never updatedAt — cold conf bumps must
  // not jump older receives to the top of the home timeline.
  sortTransactionsNewestFirst(deduped);
  return deduped;
}

/// Newest event-time first (`timestamp` / createdAt), then id. Not `updatedAt`.
void sortTransactionsNewestFirst(List<Transaction> txs) {
  txs.sort((a, b) {
    final byTime = b.timestamp.compareTo(a.timestamp);
    if (byTime != 0) return byTime;
    return b.id.compareTo(a.id);
  });
}

/// Last successfully merged history for the active session; survives refreshes.
final lastTransactionHistoryProvider =
    NotifierProvider<LastTransactionHistoryNotifier, List<Transaction>>(
  LastTransactionHistoryNotifier.new,
);

class LastTransactionHistoryNotifier extends Notifier<List<Transaction>> {
  @override
  List<Transaction> build() {
    ref.watch(sessionStorageScopeProvider);
    return const [];
  }

  void set(List<Transaction> value) => state = List.unmodifiable(value);

  /// Instant UI projection for a receive before Tor REST catches up.
  /// Remote merge later replaces / upgrades the same id.
  ///
  /// Keeps chronological order by [Transaction.timestamp] (createdAt). Conf
  /// bumps / progress notifs update the row in place — they do not prepend.
  void upsertFront(Transaction tx) {
    final id = tx.id.trim();
    if (id.isEmpty) return;
    Transaction? existing;
    for (final row in state) {
      if (row.id == id) {
        existing = row;
        break;
      }
    }
    final merged = existing == null
        ? tx
        : TransactionLedgerAdapter.mergeTransactions(existing, tx);
    final next = <Transaction>[
      merged,
      ...state.where((t) => t.id != id),
    ];
    sortTransactionsNewestFirst(next);
    state = List.unmodifiable(next);
  }
}

/// Prefer in-memory last rows (WS / optimistic) over a stale disk snapshot.
List<Transaction> _mergeLastOverLocalSnapshot({
  required List<Transaction> localCached,
  required List<Transaction> last,
}) {
  return mergeTransactionHistoryProjection(
    remote: localCached,
    last: last,
  );
}

/// Combine live updates and REST rows using the ledger's version/merge rules.
List<Transaction> mergeTransactionHistoryProjection({
  required List<Transaction>? remote,
  required List<Transaction> last,
}) {
  if (remote == null || remote.isEmpty) {
    final only = List<Transaction>.from(last);
    sortTransactionsNewestFirst(only);
    return only;
  }
  if (last.isEmpty) {
    return remote;
  }
  final byId = {for (final row in remote) row.id: row};
  for (final local in last) {
    final server = byId[local.id];
    byId[local.id] = server == null
        ? local
        : TransactionLedgerAdapter.mergeTransactions(local, server);
  }
  final combined = byId.values.toList();
  sortTransactionsNewestFirst(combined);
  return combined;
}

/// Wall-clock of the last successful remote history merge.
final transactionHistoryLastSyncProvider =
    NotifierProvider<TransactionHistoryLastSyncNotifier, DateTime?>(
  TransactionHistoryLastSyncNotifier.new,
);

class TransactionHistoryLastSyncNotifier extends Notifier<DateTime?> {
  bool refreshFailed = false;
  bool primaryLoaded = false;

  @override
  DateTime? build() {
    ref.watch(sessionStorageScopeProvider);
    refreshFailed = false;
    primaryLoaded = false;
    return null;
  }

  void touch() {
    refreshFailed = false;
    primaryLoaded = true;
    state = DateTime.now();
  }

  void markPrimaryLoaded() {
    if (primaryLoaded) return;
    primaryLoaded = true;
    ref.notifyListeners();
  }

  void markFailed() {
    if (refreshFailed) return;
    refreshFailed = true;
    ref.notifyListeners();
  }
}

final transactionHistoryReadinessProvider =
    Provider<({DateTime? lastSyncedAt, bool failed, bool primaryLoaded})>(
        (ref) {
  final lastSyncedAt = ref.watch(transactionHistoryLastSyncProvider);
  final sync = ref.read(transactionHistoryLastSyncProvider.notifier);
  return (
    lastSyncedAt: lastSyncedAt,
    failed: sync.refreshFailed,
    primaryLoaded: sync.primaryLoaded,
  );
});

/// Max server `updatedAt` seen in the last successful remote batch (for `?since=`).
final transactionHistoryCursorProvider =
    NotifierProvider<TransactionHistoryCursorNotifier, DateTime?>(
  TransactionHistoryCursorNotifier.new,
);

class TransactionHistoryCursorNotifier extends Notifier<DateTime?> {
  @override
  DateTime? build() {
    ref.watch(sessionStorageScopeProvider);
    return null;
  }

  void advance(Iterable<Transaction> rows) {
    DateTime? maxAt = state;
    for (final tx in rows) {
      final at = tx.effectiveUpdatedAt.toUtc();
      if (maxAt == null || at.isAfter(maxAt)) {
        maxAt = at;
      }
    }
    if (maxAt != null) {
      state = maxAt;
    }
  }

  void reset() => state = null;
}

/// When armed, the next history pull ignores local `?since=` and fetches page 0 full.
///
/// [transactionHistoryCursorProvider.reset] alone is not enough: with a non-empty
/// local cache the provider still derived `since` from max(local.updatedAt).
final transactionHistoryForceFullProvider =
    NotifierProvider<TransactionHistoryForceFullNotifier, bool>(
  TransactionHistoryForceFullNotifier.new,
);

class TransactionHistoryForceFullNotifier extends Notifier<bool> {
  @override
  bool build() {
    ref.watch(sessionStorageScopeProvider);
    return false;
  }

  void arm() => state = true;

  void clear() => state = false;
}

/// Kept for tests / call-sites that still score address completeness.
int transactionAddressCompletenessBonus(Transaction transaction) {
  var score = 0;

  if (transaction.fromAddress.trim().isNotEmpty) {
    score += 2;
  }
  if (transaction.toAddress.trim().isNotEmpty) {
    score += 2;
  }
  if ((transaction.lightningInvoice ?? '').trim().isNotEmpty) {
    score += 2;
  }
  if ((transaction.externalTransferId ?? '').trim().isNotEmpty) {
    score += 2;
  }

  return score;
}

DateTime? _lastExternalTransfersFetch;
List<ExternalTransfer>? _cachedExternalTransfers;
String? _externalTransfersScope;

DateTime? _lastPaymentLinksFetch;
List<PaymentLink>? _cachedPaymentLinks;
String? _paymentLinksScope;

void invalidateExternalHistoryCache() {
  _lastExternalTransfersFetch = null;
  _cachedExternalTransfers = null;
  _externalTransfersScope = null;
  _lastPaymentLinksFetch = null;
  _cachedPaymentLinks = null;
  _paymentLinksScope = null;
}

Future<List<ExternalTransfer>> _loadExternalTransfersSafely(
  Ref ref, {
  bool force = false,
}) async {
  final scope = ref.watch(sessionStorageScopeProvider);
  if (scope == null) {
    return const <ExternalTransfer>[];
  }

  final now = DateTime.now();
  if (!force &&
      _externalTransfersScope == scope &&
      _cachedExternalTransfers != null &&
      _lastExternalTransfersFetch != null &&
      now.difference(_lastExternalTransfersFetch!) < const Duration(seconds: 60)) {
    return _cachedExternalTransfers!;
  }

  try {
    final result = await ref
        .watch(transactionRepositoryProvider)
        .getExternalTransfers();
    _externalTransfersScope = scope;
    _cachedExternalTransfers = result;
    _lastExternalTransfersFetch = now;
    return result;
  } catch (_) {
    return _cachedExternalTransfers ?? const <ExternalTransfer>[];
  }
}

Future<List<PaymentLink>> _loadPaymentLinksSafely(
  Ref ref, {
  bool force = false,
}) async {
  final scope = ref.watch(sessionStorageScopeProvider);
  if (scope == null) {
    return const <PaymentLink>[];
  }

  final now = DateTime.now();
  if (!force &&
      _paymentLinksScope == scope &&
      _cachedPaymentLinks != null &&
      _lastPaymentLinksFetch != null &&
      now.difference(_lastPaymentLinksFetch!) < const Duration(seconds: 60)) {
    return _cachedPaymentLinks!;
  }

  try {
    final result =
        await ref.watch(transactionRepositoryProvider).getPaymentLinks();
    _paymentLinksScope = scope;
    _cachedPaymentLinks = result;
    _lastPaymentLinksFetch = now;
    return result;
  } catch (_) {
    return _cachedPaymentLinks ?? const <PaymentLink>[];
  }
}

// ==================== Transaction History (API) ====================

/// Busca o histórico de transações a partir do dashboard KFE.
///
/// O cache fica indexado pelo escopo da sessão para impedir que histórico de uma
/// conta seja reutilizado por outra após troca de usuário no mesmo app.
class TransactionHistoryRevision extends Notifier<int> {
  TransactionHistoryRevision(String _);
  @override
  int build() => 0;
  void refresh() => state++;
}

/// Invalidates cached queries for this account, without recreating repositories
/// or issuing queries for a different account's retained family instances.
final transactionHistoryRevisionProvider =
    NotifierProvider.family<TransactionHistoryRevision, int, String>(
        TransactionHistoryRevision.new);

void invalidateTransactionHistoryProjection(Ref ref) {
  final account = ref.read(sessionStorageScopeProvider);
  if (account != null) {
    ref.read(transactionHistoryRevisionProvider(account).notifier).refresh();
  }
  ref.invalidate(transactionHistoryProvider);
  ref.invalidate(pagedTransactionHistoryProvider);
}

final transactionHistoryProvider = FutureProvider<List<Transaction>>((
  ref,
) async {
  final sessionScope = ref.watch(sessionStorageScopeProvider);
  if (sessionScope == null) {
    return const <Transaction>[];
  }
  return ref.watch(_scopedTransactionHistoryProvider(sessionScope).future);
}, retry: (_, __) => null);

final _scopedTransactionHistoryProvider =
    FutureProvider.family<List<Transaction>, String>((ref, sessionScope) async {
  if (ref.watch(sessionStorageScopeProvider) != sessionScope) return const [];
  bool ownsSession() =>
      ref.mounted && ref.read(sessionStorageScopeProvider) == sessionScope;

  ref.watch(transactionHistoryRevisionProvider(sessionScope));
  final ledgerRepo = ref.watch(ledgerRepositoryProvider);
  final localStore = ref.watch(localTransactionHistoryStoreProvider);
  final ledgerSync = LocalLedgerSync(localStore);
  final localCached = await localStore.load(sessionScope);
  if (!ownsSession()) return const [];

  if (localCached.isNotEmpty) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!ownsSession()) return;
      // Never clobber WS/optimistic rows that are only in memory yet.
      final last = ref.read(lastTransactionHistoryProvider);
      ref.read(lastTransactionHistoryProvider.notifier).set(
            _mergeLastOverLocalSnapshot(
              localCached: localCached,
              last: last,
            ),
          );
    });
  }

  // Incremental: only rows updated after last cursor when we already have local.
  // Manual pull-to-refresh arms [transactionHistoryForceFullProvider] so we do
  // not keep deriving `since` from the local max (which skipped brand-new rows).
  final forceFull = ref.read(transactionHistoryForceFullProvider);
  if (forceFull) {
    ref.read(transactionHistoryForceFullProvider.notifier).clear();
    invalidateExternalHistoryCache();
  }
  final cursor = ref.read(transactionHistoryCursorProvider);
  DateTime? since;
  if (!forceFull && localCached.isNotEmpty && cursor != null) {
    // 90s skew buffer so clock/partition edges do not skip confs.
    since = cursor.toUtc().subtract(const Duration(seconds: 90));
  } else if (!forceFull && localCached.isNotEmpty) {
    DateTime? maxLocal;
    for (final tx in localCached) {
      final at = tx.effectiveUpdatedAt.toUtc();
      if (maxLocal == null || at.isAfter(maxLocal)) maxLocal = at;
    }
    if (maxLocal != null) {
      since = maxLocal.subtract(const Duration(seconds: 90));
    }
  }

  // Wider first page so open confs / recent activity stay in the live window.
  if (since != null) {
    // fire-and-forget counter
    // ignore: unawaited_futures
    LedgerTelemetry.recordIncrementalPull();
  } else {
    // ignore: unawaited_futures
    LedgerTelemetry.recordFullPull();
  }

  var result = await ledgerRepo.getHistory(page: 0, size: 100, since: since);
  if (!ownsSession()) return const [];
  if (since != null) {
    var batch = result.fold((_) => <Transaction>[], (rows) => rows);
    final all = List<Transaction>.from(batch);
    final seen = all.map((row) => row.id).toSet();
    var page = 1;
    // Consume the complete incremental interval before advancing its checkpoint.
    // A failed page leaves the previous checkpoint intact and follows the normal
    // offline/error branch below, rather than committing a partial history.
    while (batch.length == 100) {
      final next =
          await ledgerRepo.getHistory(page: page++, size: 100, since: since);
      if (!ownsSession()) return const [];
      if (next.isLeft()) {
        result = next;
        break;
      }
      batch = next.fold((_) => <Transaction>[], (rows) => rows);
      final fresh = batch.where((row) => seen.add(row.id)).toList();
      if (batch.isNotEmpty && fresh.isEmpty) {
        throw StateError('History pagination did not advance.');
      }
      all.addAll(fresh);
      result = next.map((_) => all);
    }
  }
  return result.fold(
    (failure) async {
      ref.read(transactionHistoryLastSyncProvider.notifier).markFailed();
      // Offline / unreachable — serve secure local projection.
      if (localCached.isNotEmpty) {
        // ignore: unawaited_futures
        LedgerTelemetry.recordOfflineServed();
        final projected = _mergeLastOverLocalSnapshot(
          localCached: localCached,
          last: ref.read(lastTransactionHistoryProvider),
        );
        ref.read(lastTransactionHistoryProvider.notifier).set(projected);
        return projected;
      }
      throw Exception(failure.message);
    },
    (transactions) async {
      final primary = mergeTransactionHistoryProjection(
        remote: transactions,
        last: _mergeLastOverLocalSnapshot(
          localCached: localCached,
          last: ref.read(lastTransactionHistoryProvider),
        ),
      );
      ref.read(lastTransactionHistoryProvider.notifier).set(primary);
      ref.read(transactionHistoryLastSyncProvider.notifier).markPrimaryLoaded();
      final externalTransfers = await _loadExternalTransfersSafely(ref);
      if (!ownsSession()) return const [];
      final paymentLinks = await _loadPaymentLinksSafely(ref);
      if (!ownsSession()) return const [];
      final online = _mergeExternalHistory(
        kfeTransactions: transactions,
        externalTransfers: externalTransfers,
        paymentLinks: paymentLinks,
      );
      // Detect conf upgrades for telemetry (local 0 → remote N).
      if (localCached.isNotEmpty && online.isNotEmpty) {
        final localById = {
          for (final t in localCached) t.id: t.confirmations,
        };
        for (final t in online) {
          final prev = localById[t.id];
          if (prev != null && t.confirmations > prev) {
            // ignore: unawaited_futures
            LedgerTelemetry.recordMergeUpgraded();
            break;
          }
        }
      }
      // LocalLedgerSync: field-level merge + durable projection.
      final merged = await ledgerSync.hydrateAndMerge(
        sessionScope: sessionScope,
        remote: online,
      );
      if (!ownsSession()) return const [];
      // Keep any WS/optimistic rows the incremental remote batch has not
      // echoed yet (common right after onchain settle while Tor catches up).
      final projected = mergeTransactionHistoryProjection(
        remote: merged,
        last: ref.read(lastTransactionHistoryProvider),
      );
      ref.read(lastTransactionHistoryProvider.notifier).set(projected);
      ref.read(transactionHistoryLastSyncProvider.notifier).touch();
      ref.read(transactionHistoryCursorProvider.notifier).advance(transactions);
      return projected;
    },
  );
}, retry: (_, __) => null);

final pagedTransactionHistoryProvider =
    FutureProvider.family<List<Transaction>, ({int page, int size})>((
  ref,
  request,
) async {
  final sessionScope = ref.watch(sessionStorageScopeProvider);
  if (sessionScope == null) {
    return const <Transaction>[];
  }
  return ref.watch(_scopedPagedTransactionHistoryProvider((
    sessionScope: sessionScope,
    page: request.page,
    size: request.size,
  )).future);
}, retry: (_, __) => null);

final _scopedPagedTransactionHistoryProvider = FutureProvider.family<
    List<Transaction>,
    ({String sessionScope, int page, int size})>((ref, request) async {
  if (ref.watch(sessionStorageScopeProvider) != request.sessionScope) {
    return const [];
  }
  bool ownsSession() =>
      ref.mounted &&
      ref.read(sessionStorageScopeProvider) == request.sessionScope;

  ref.watch(transactionHistoryRevisionProvider(request.sessionScope));
  // Page 0 shares the same LocalLedgerSync projection as the main feed.
  if (request.page == 0) {
    final full = await ref.watch(transactionHistoryProvider.future);
    if (!ownsSession()) return const [];
    return full.take(request.size).toList(growable: false);
  }

  // Deeper pages are remote-only (not persisted); UI rarely paginates past 0.
  final ledgerRepo = ref.watch(ledgerRepositoryProvider);
  final result = await ledgerRepo.getHistory(
    page: request.page,
    size: request.size,
  );
  if (!ownsSession()) return const [];
  return result.fold(
    (failure) => throw Exception(failure.message),
    (transactions) => transactions,
  );
}, retry: (_, __) => null);

/// Histórico filtrado por tipo
final filteredTransactionsProvider = Provider<AsyncValue<List<Transaction>>>((
  ref,
) {
  final historyAsync = ref.watch(transactionHistoryProvider);
  final filter = ref.watch(transactionFilterProvider);

  return historyAsync.whenData((txs) {
    switch (filter) {
      case TransactionFilter.all:
        return txs;
      case TransactionFilter.send:
        return txs
            .where(
              (tx) =>
                  tx.type == TransactionType.send ||
                  tx.type == TransactionType.withdrawal,
            )
            .toList();
      case TransactionFilter.receive:
        return txs
            .where(
              (tx) =>
                  tx.type == TransactionType.receive ||
                  tx.type == TransactionType.deposit,
            )
            .toList();
    }
  });
});

final transactionsByWalletProvider =
    FutureProvider.family<List<Transaction>, String>((ref, address) async {
  final historyAsync = await ref.watch(transactionHistoryProvider.future);
  return historyAsync
      .where((tx) => tx.fromAddress == address || tx.toAddress == address)
      .toList();
});

// ==================== Fee Estimation ====================

final feeEstimateProvider = FutureProvider.family<FeeEstimate, double>((
  ref,
  amount,
) async {
  final repo = ref.watch(transactionRepositoryProvider);
  return repo.estimateFee(amount);
});

// ==================== Transaction Status ====================

final txStatusProvider = FutureProvider.family<TxStatus, String>((
  ref,
  txid,
) async {
  if (ref.watch(sessionStorageScopeProvider) == null) {
    throw Exception('Nao autenticado');
  }

  final repo = ref.watch(transactionRepositoryProvider);
  return repo.getTransactionStatus(txid);
});

// ==================== Deposit Address ====================

final depositAddressProvider = FutureProvider<String>((ref) async {
  if (ref.watch(sessionStorageScopeProvider) == null) {
    throw Exception('Nao autenticado');
  }

  final repo = ref.watch(transactionRepositoryProvider);
  final walletState = ref.watch(walletProvider);

  if (walletState is WalletLoaded && walletState.wallets.isNotEmpty) {
    final walletName = walletState.wallets.first.name.trim();
    if (walletName.isNotEmpty) {
      try {
        final profile =
            await repo.getWalletNetworkProfile(walletName: walletName);
        final onchainAddress = profile.onchainAddress.trim();
        if (onchainAddress.isNotEmpty) {
          return onchainAddress;
        }
      } catch (error) {
        throw Exception(
            'Nao foi possivel carregar o endereco on-chain real: $error');
      }
    }
  }

  throw Exception(
      'Nenhuma carteira com perfil de rede disponivel para deposito.');
});

// ==================== Deposits ====================

final depositsProvider = FutureProvider<List<Deposit>>((ref) async {
  final historyAsync = await ref.watch(transactionHistoryProvider.future);
  return historyAsync
      .where((t) =>
          t.type == TransactionType.receive ||
          t.type == TransactionType.deposit)
      .map((t) => Deposit(
            id: t.id.hashCode,
            userId: 0,
            txid: t.id,
            fromAddress: t.fromAddress,
            toAddress: t.toAddress,
            amountBtc: t.amountSatoshis / 100000000,
            confirmations: t.confirmations,
            status: t.status == TransactionStatus.confirmed
                ? 'credited'
                : 'pending',
            createdAt: t.timestamp,
          ))
      .toList();
});

final depositBalanceProvider = FutureProvider<double>((ref) async {
  if (ref.watch(sessionStorageScopeProvider) == null) {
    return 0.0;
  }

  final repo = ref.watch(transactionRepositoryProvider);
  return repo.getDepositBalance();
});

final depositDetailProvider = FutureProvider.family<Deposit, String>((
  ref,
  txid,
) async {
  if (ref.watch(sessionStorageScopeProvider) == null) {
    throw Exception('Nao autenticado');
  }

  final repo = ref.watch(transactionRepositoryProvider);
  return repo.getDeposit(txid);
});

// ==================== Payment Links ====================

final paymentLinksProvider = FutureProvider<List<PaymentLink>>((ref) async {
  if (ref.watch(sessionStorageScopeProvider) == null) {
    return const <PaymentLink>[];
  }

  final repo = ref.watch(transactionRepositoryProvider);
  final archived = ref.watch(activityArchiveProvider);
  final links = await repo.getPaymentLinks();
  // Archived cancelled links leave the global pending strip.
  return links
      .where((link) => !archived.contains(paymentLinkArchiveId(link.id)))
      .toList(growable: false);
});

final externalTransfersProvider = FutureProvider<List<ExternalTransfer>>((
  ref,
) async {
  if (ref.watch(sessionStorageScopeProvider) == null) {
    return const <ExternalTransfer>[];
  }

  final repo = ref.watch(transactionRepositoryProvider);
  final transfers = await repo.getExternalTransfers();
  final sorted = List<ExternalTransfer>.from(transfers)
    ..sort((a, b) {
      final left = a.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      final right = b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      return right.compareTo(left);
    });
  return sorted;
});

final externalTransferDetailProvider =
    FutureProvider.family<ExternalTransfer, String>((ref, transferId) async {
  final repo = ref.watch(transactionRepositoryProvider);
  return repo.getExternalTransfer(transferId);
});

// ==================== Action Notifiers ====================

/// State for async operations
class AsyncActionState {
  final bool isLoading;
  final String? error;
  final Object? cause;
  final dynamic result;

  const AsyncActionState(
      {this.isLoading = false, this.error, this.cause, this.result});

  AsyncActionState copyWith(
      {bool? isLoading, String? error, Object? cause, dynamic result}) {
    return AsyncActionState(
      isLoading: isLoading ?? this.isLoading,
      error: error,
      cause: cause,
      result: result ?? this.result,
    );
  }
}

/// Notifier para envio de transações Bitcoin
class SendTransactionNotifier extends Notifier<AsyncActionState> {
  late TransactionRepository _repository;

  @override
  AsyncActionState build() {
    _repository = ref.watch(transactionRepositoryProvider);
    return const AsyncActionState();
  }

  Future<TxStatus?> send({
    required String toAddress,
    required double amount,
    required int feeSatoshis,
    String? fromWalletId,
    String? fromAddress,
    String? context,
    String? passkeyAssertionJson,
    String? confirmationPassphrase,
    String? totpCode,
    String? idempotencyKey,
    int? requestTimestamp,
    String? appPin,
  }) async {
    state = const AsyncActionState(isLoading: true);
    final operationIdempotencyKey = idempotencyKey?.trim().isNotEmpty == true
        ? idempotencyKey!
        : const Uuid().v4();
    try {
      final result = await _repository.sendTransaction(
        toAddress: toAddress,
        amount: amount,
        feeSatoshis: feeSatoshis,
        fromWalletId: fromWalletId,
        fromAddress: fromAddress,
        context: context,
        passkeyAssertionJson: passkeyAssertionJson,
        confirmationPassphrase: confirmationPassphrase,
        totpCode: totpCode,
        idempotencyKey: operationIdempotencyKey,
        requestTimestamp: requestTimestamp,
        appPin: appPin,
      );

      // Refresh history from API after successful transaction
      await _refreshAfterMoneyMoved(ref);

      state = AsyncActionState(result: result);
      return result;
    } catch (e) {
      final stepUp = _extractStepUpChallenge(e);
      if (stepUp != null) {
        return _retrySendWithPasskeyChallenge(
          initialChallenge: stepUp.legacyChallenge,
          actionRequired: stepUp.actionRequired,
          toAddress: toAddress,
          amount: amount,
          feeSatoshis: feeSatoshis,
          fromWalletId: fromWalletId,
          fromAddress: fromAddress,
          context: context,
          confirmationPassphrase: confirmationPassphrase,
          totpCode: totpCode,
          idempotencyKey: operationIdempotencyKey,
          requestTimestamp: requestTimestamp,
          appPin: appPin,
        );
      }

      state = AsyncActionState(error: e.toString(), cause: e);
      return null;
    }
  }

  Future<TxStatus?> _retrySendWithPasskeyChallenge({
    required String initialChallenge,
    PasskeyActionRequired? actionRequired,
    required String toAddress,
    required double amount,
    required int feeSatoshis,
    String? fromWalletId,
    String? fromAddress,
    String? context,
    String? confirmationPassphrase,
    String? totpCode,
    String? idempotencyKey,
    int? requestTimestamp,
    String? appPin,
  }) async {
    var challenge = initialChallenge;
    var stepUpAction = actionRequired;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final assertion = await _collectPaymentAuthorization(
            () => buildTransactionalPasskeyAssertion(
                  ref: ref,
                  challenge: challenge,
                  actionRequired: stepUpAction,
                ));
        final result = await _repository.sendTransaction(
          toAddress: toAddress,
          amount: amount,
          feeSatoshis: feeSatoshis,
          fromWalletId: fromWalletId,
          fromAddress: fromAddress,
          context: context,
          passkeyAssertionJson: assertion.json,
          confirmationPassphrase: confirmationPassphrase,
          totpCode: totpCode,
          idempotencyKey: idempotencyKey,
          requestTimestamp: requestTimestamp,
          appPin: appPin,
        );
        await assertion.commitIfNeeded();

        await _refreshAfterMoneyMoved(ref);
        state = AsyncActionState(result: result);
        return result;
      } catch (signErr) {
        if (signErr is PaymentAuthorizationCancelledException) {
          state = AsyncActionState(cause: signErr);
          return null;
        }
        final renewed = _extractStepUpChallenge(signErr);
        if (renewed == null ||
            renewed.legacyChallenge == challenge ||
            attempt == 1) {
          state = AsyncActionState(error: signErr.toString(), cause: signErr);
          return null;
        }
        challenge = renewed.legacyChallenge;
        stepUpAction = renewed.actionRequired;
      }
    }
    return null;
  }

  void reset() => state = const AsyncActionState();
}

final sendTransactionProvider =
    NotifierProvider<SendTransactionNotifier, AsyncActionState>(
        SendTransactionNotifier.new);

/// Notifier para Payment Links
class PaymentLinkNotifier extends Notifier<AsyncActionState> {
  final Future<String> Function(String)? _passkeyAssertionBuilder;
  late TransactionRepository _repository;

  PaymentLinkNotifier({
    Future<String> Function(String)? passkeyAssertionBuilder,
  }) : _passkeyAssertionBuilder = passkeyAssertionBuilder;

  @override
  AsyncActionState build() {
    _repository = ref.watch(transactionRepositoryProvider);
    return const AsyncActionState();
  }

  Future<PaymentLink?> create({
    required double amount,
    required String receiverWalletName,
    int? expiresIn,
    String rail = 'ONCHAIN',
    String? walletId,
  }) async {
    state = const AsyncActionState(isLoading: true);
    try {
      final normalizedRail = rail.trim().toUpperCase();
      final result = await _repository.createPaymentLink(
        amount: amount,
        description: 'Recebimento $receiverWalletName',
        expiresInMinutes: expiresIn ?? 60,
        visibility: 'PRIVATE',
        confirmationMode: 'USER_ACTION_REQUIRED',
        amountLocked: true,
        referenceLabel: receiverWalletName,
        metadata: {
          'walletName': receiverWalletName,
          if (walletId != null && walletId.trim().isNotEmpty)
            'walletId': walletId.trim(),
          'rail': normalizedRail.isEmpty ? 'ONCHAIN' : normalizedRail,
          'source': 'receive_flow',
        },
      );
      await _refreshAfterMoneyMoved(ref);
      state = AsyncActionState(result: result);
      return result;
    } catch (e) {
      state = AsyncActionState(error: e.toString(), cause: e);
      return null;
    }
  }

  Future<TxStatus?> pay({
    required String linkId,
    required String payerWalletId,
    String? totpCode,
    String? confirmationPassphrase,
    String? passkeyAssertionJson,
    String? idempotencyKey,
    String? appPin,
  }) async {
    state = const AsyncActionState(isLoading: true);
    final operationIdempotencyKey = idempotencyKey?.trim().isNotEmpty == true
        ? idempotencyKey!.trim()
        : const Uuid().v4();
    try {
      final link = await _repository.getPaymentLink(linkId);
      _ensurePaymentLinkPayable(link);
      final result = await _repository.withdraw(
        fromWalletName: payerWalletId,
        toAddress: _withdrawalDestination(link),
        paymentRequest: _paymentRequestPublicId(link),
        amount: link.amountBtc,
        description: link.description.isNotEmpty
            ? link.description
            : 'Pagamento de link',
        confirmationPassphrase: confirmationPassphrase,
        passkeyAssertionJson: passkeyAssertionJson,
        totpCode: totpCode,
        idempotencyKey: operationIdempotencyKey,
        appPin: appPin,
      );
      await _refreshAfterMoneyMoved(ref);
      state = AsyncActionState(result: result);
      return result;
    } catch (e) {
      final stepUp = _extractStepUpChallenge(e);
      if (stepUp != null) {
        return _retryPaymentLinkWithPasskeyChallenge(
          initialChallenge: stepUp.legacyChallenge,
          actionRequired: stepUp.actionRequired,
          linkId: linkId,
          payerWalletId: payerWalletId,
          confirmationPassphrase: confirmationPassphrase,
          totpCode: totpCode,
          idempotencyKey: operationIdempotencyKey,
          appPin: appPin,
        );
      }

      state = AsyncActionState(error: e.toString(), cause: e);
      return null;
    }
  }

  void _ensurePaymentLinkIsNotSelfPay(PaymentLink link) {
    final authState = ref.read(authControllerProvider);
    if (authState is! AuthAuthenticated) {
      return;
    }
    final currentUserId = int.tryParse(authState.user.id.trim());
    if (currentUserId != null && currentUserId == link.userId) {
      throw _paymentLinkSelfPayException;
    }
  }

  void _ensurePaymentLinkPayable(PaymentLink link) {
    _ensurePaymentLinkIsNotSelfPay(link);
    final status = link.status.trim().toUpperCase();
    if (const {'PAID', 'COMPLETED', 'SETTLED'}.contains(status)) {
      throw const ValidationException(
        message: 'Payment link has already been paid.',
        statusCode: 409,
        errorCode: 'ERR_KFE_PAYMENT_LINK_ALREADY_PAID',
      );
    }
    if (link.terminal ||
        link.isExpired ||
        const {'CANCELLED', 'CANCELED', 'HIDDEN', 'EXPIRED'}.contains(status)) {
      throw const ValidationException(
        message: 'Payment link is no longer open.',
        statusCode: 409,
        errorCode: 'ERR_KFE_PAYMENT_LINK_NOT_OPEN',
      );
    }
  }

  /// In-app payment of any Kerosene payment request settles on the INTERNAL ledger.
  /// LIGHTNING-rail requests still use publicId + destination wallet (LND self-pay denied).
  String _withdrawalDestination(PaymentLink link) {
    final destinationHash = link.destinationHash?.trim();
    if (destinationHash != null && destinationHash.isNotEmpty) {
      return destinationHash;
    }
    // Legacy INTERNAL-only path; on-chain external links still use deposit address.
    if (link.paymentRail.trim().toUpperCase() == 'ONCHAIN') {
      return link.depositAddress;
    }
    throw const ValidationException(
      message: 'Payment link destination wallet is missing.',
      statusCode: 422,
      errorCode: 'ERR_KFE_PAYMENT_LINK_DESTINATION_MISSING',
    );
  }

  String? _paymentRequestPublicId(PaymentLink link) {
    final rail = link.paymentRail.trim().toUpperCase();
    // INTERNAL + LIGHTNING platform requests pay via ledger + publicId.
    if (rail != 'INTERNAL' && rail != 'LIGHTNING') {
      return null;
    }

    final publicId = link.id.trim();
    if (publicId.isEmpty) {
      throw const ValidationException(
        message: 'Internal payment link reference is missing.',
        statusCode: 422,
        errorCode: 'ERR_KFE_PAYMENT_LINK_REFERENCE_MISSING',
      );
    }
    return publicId;
  }

  Future<TxStatus?> _retryPaymentLinkWithPasskeyChallenge({
    required String initialChallenge,
    PasskeyActionRequired? actionRequired,
    required String linkId,
    required String payerWalletId,
    String? confirmationPassphrase,
    String? totpCode,
    required String idempotencyKey,
    String? appPin,
  }) async {
    var challenge = initialChallenge;
    var stepUpAction = actionRequired;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final link = await _repository.getPaymentLink(linkId);
        _ensurePaymentLinkPayable(link);
        final assertion = await _collectPaymentAuthorization(() async {
          if (_passkeyAssertionBuilder != null &&
              stepUpAction?.isFinancialApproval != true) {
            return TransactionalPasskeyAssertion(
              json: await _passkeyAssertionBuilder(challenge),
            );
          }
          return buildTransactionalPasskeyAssertion(
            ref: ref,
            challenge: challenge,
            actionRequired: stepUpAction,
          );
        });
        final result = await _repository.withdraw(
          fromWalletName: payerWalletId,
          toAddress: _withdrawalDestination(link),
          paymentRequest: _paymentRequestPublicId(link),
          amount: link.amountBtc,
          description: link.description.isNotEmpty
              ? link.description
              : 'Pagamento de link',
          confirmationPassphrase: confirmationPassphrase,
          passkeyAssertionJson: assertion.json,
          totpCode: totpCode,
          idempotencyKey: idempotencyKey,
          appPin: appPin,
        );
        await assertion.commitIfNeeded();

        await _refreshAfterMoneyMoved(ref);
        state = AsyncActionState(result: result);
        return result;
      } catch (signErr) {
        if (signErr is PaymentAuthorizationCancelledException) {
          state = AsyncActionState(cause: signErr);
          return null;
        }
        final renewed = _extractStepUpChallenge(signErr);
        if (renewed == null ||
            renewed.legacyChallenge == challenge ||
            attempt == 1) {
          state = AsyncActionState(error: signErr.toString(), cause: signErr);
          return null;
        }
        challenge = renewed.legacyChallenge;
        stepUpAction = renewed.actionRequired;
      }
    }
    return null;
  }

  void reset() => state = const AsyncActionState();
}

final paymentLinkNotifierProvider =
    NotifierProvider<PaymentLinkNotifier, AsyncActionState>(
        () => PaymentLinkNotifier());

/// Notifier para Saques Externos
class WithdrawNotifier extends Notifier<AsyncActionState> {
  late TransactionRepository _repository;

  @override
  AsyncActionState build() {
    _repository = ref.watch(transactionRepositoryProvider);
    return const AsyncActionState();
  }

  Future<TxStatus?> withdraw({
    required String fromWalletName,
    String? toAddress,
    String? paymentRequest,
    required double amount,
    String? totpCode,
    bool isLightning = false,
    double networkFeeBtc = 0,
    int? networkFeeSats,
    double maxRoutingFeeBtc = 0.000001,
    int? feeRateSatPerVbyte,
    int? feeTargetBlocks,
    String? description,
    String? confirmationPassphrase,
    String? passkeyAssertionJson,
    String? idempotencyKey,
    String? appPin,
  }) async {
    state = const AsyncActionState(isLoading: true);
    final operationIdempotencyKey = idempotencyKey?.trim().isNotEmpty == true
        ? idempotencyKey!.trim()
        : const Uuid().v4();
    try {
      final result = await _repository.withdraw(
        fromWalletName: fromWalletName,
        toAddress: toAddress,
        paymentRequest: paymentRequest,
        amount: amount,
        totpCode: totpCode,
        isLightning: isLightning,
        networkFeeBtc: networkFeeBtc,
        networkFeeSats: networkFeeSats,
        maxRoutingFeeBtc: maxRoutingFeeBtc,
        feeRateSatPerVbyte: feeRateSatPerVbyte,
        feeTargetBlocks: feeTargetBlocks,
        description: description,
        confirmationPassphrase: confirmationPassphrase,
        passkeyAssertionJson: passkeyAssertionJson,
        idempotencyKey: operationIdempotencyKey,
        appPin: appPin,
      );

      await _refreshAfterMoneyMoved(ref);

      state = AsyncActionState(result: result);
      return result;
    } catch (e) {
      final stepUp = _extractStepUpChallenge(e);
      if (stepUp != null) {
        try {
          return await _retryWithdrawWithPasskeyChallenge(
            initialChallenge: stepUp.legacyChallenge,
            actionRequired: stepUp.actionRequired,
            fromWalletName: fromWalletName,
            toAddress: toAddress,
            paymentRequest: paymentRequest,
            amount: amount,
            totpCode: totpCode,
            isLightning: isLightning,
            networkFeeBtc: networkFeeBtc,
            networkFeeSats: networkFeeSats,
            maxRoutingFeeBtc: maxRoutingFeeBtc,
            feeRateSatPerVbyte: feeRateSatPerVbyte,
            feeTargetBlocks: feeTargetBlocks,
            description: description,
            confirmationPassphrase: confirmationPassphrase,
            idempotencyKey: operationIdempotencyKey,
            appPin: appPin,
          );
        } catch (retryErr) {
          // Never leave the confirmation UI spinning after step-up failure.
          state = AsyncActionState(error: retryErr.toString(), cause: retryErr);
          return null;
        }
      }

      state = AsyncActionState(error: e.toString(), cause: e);
      return null;
    }
  }

  Future<TxStatus?> _retryWithdrawWithPasskeyChallenge({
    required String initialChallenge,
    PasskeyActionRequired? actionRequired,
    required String fromWalletName,
    String? toAddress,
    String? paymentRequest,
    required double amount,
    String? totpCode,
    bool isLightning = false,
    double networkFeeBtc = 0,
    int? networkFeeSats,
    double maxRoutingFeeBtc = 0.000001,
    int? feeRateSatPerVbyte,
    int? feeTargetBlocks,
    String? description,
    String? confirmationPassphrase,
    required String idempotencyKey,
    String? appPin,
  }) async {
    var challenge = initialChallenge;
    var stepUpAction = actionRequired;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final assertion = await _collectPaymentAuthorization(
            () => buildTransactionalPasskeyAssertion(
                  ref: ref,
                  challenge: challenge,
                  actionRequired: stepUpAction,
                ));
        final result = await _repository.withdraw(
          fromWalletName: fromWalletName,
          toAddress: toAddress,
          paymentRequest: paymentRequest,
          amount: amount,
          totpCode: totpCode,
          isLightning: isLightning,
          networkFeeBtc: networkFeeBtc,
          networkFeeSats: networkFeeSats,
          maxRoutingFeeBtc: maxRoutingFeeBtc,
          feeRateSatPerVbyte: feeRateSatPerVbyte,
          feeTargetBlocks: feeTargetBlocks,
          description: description,
          confirmationPassphrase: confirmationPassphrase,
          passkeyAssertionJson: assertion.json,
          idempotencyKey: idempotencyKey,
          appPin: appPin,
        );
        await assertion.commitIfNeeded();

        await _refreshAfterMoneyMoved(ref);
        state = AsyncActionState(result: result);
        return result;
      } catch (signErr) {
        if (signErr is PaymentAuthorizationCancelledException) {
          state = AsyncActionState(cause: signErr);
          return null;
        }
        final renewed = _extractStepUpChallenge(signErr);
        if (renewed == null ||
            renewed.legacyChallenge == challenge ||
            attempt == 1) {
          state = AsyncActionState(error: signErr.toString(), cause: signErr);
          return null;
        }
        challenge = renewed.legacyChallenge;
        stepUpAction = renewed.actionRequired;
      }
    }
    // Exhausted step-up retries — never leave confirmation UI spinning.
    if (state.isLoading) {
      state = const AsyncActionState(
        error: 'Não foi possível concluir a autorização do envio.',
      );
    }
    return null;
  }

  void reset() => state = const AsyncActionState();
}

final withdrawProvider =
    NotifierProvider<WithdrawNotifier, AsyncActionState>(WithdrawNotifier.new);

// Keep cancellation classification inside the local proof step. A later RPC
// error may mention cancellation while its financial outcome is still unknown.
Future<TransactionalPasskeyAssertion> _collectPaymentAuthorization(
    Future<TransactionalPasskeyAssertion> Function() collect) async {
  try {
    return await collect();
  } catch (error) {
    if (isAuthUserCancellation(error)) {
      throw const PaymentAuthorizationCancelledException();
    }
    rethrow;
  }
}

/// True when the user dismissed device-key / passkey / vault biometrics mid-flow.
///
/// Prefer known error codes; string matching is a narrow fallback only.
bool isAuthUserCancellation(Object error) {
  if (error is DeviceKeyException) {
    return error.code == 'ERR_AUTH_DEVICE_KEY_AUTH_CANCELLED';
  }
  if (error is SovereignAuthException) {
    return error.code == SovereignAuthErrorCodes.authCancelled ||
        error.code == 'ERR_AUTH_PASSKEY_AUTH_CANCELLED';
  }

  final raw = error.toString();
  const cancelCodes = <String>[
    'ERR_AUTH_DEVICE_KEY_AUTH_CANCELLED',
    'ERR_AUTH_PASSKEY_AUTH_CANCELLED',
    'ERR_COLD_VAULT_AUTH_CANCELLED',
  ];
  for (final code in cancelCodes) {
    if (raw.contains(code)) return true;
  }

  // Narrow OS / plugin messages — avoid matching "cannot cancel subscription".
  final lower = raw.toLowerCase();
  if (lower.contains('usercanceled') ||
      lower.contains('user_canceled') ||
      lower.contains('user cancelled') ||
      lower.contains('user canceled')) {
    return true;
  }
  return false;
}

class _StepUpChallenge {
  final String legacyChallenge;
  final PasskeyActionRequired? actionRequired;

  const _StepUpChallenge({
    required this.legacyChallenge,
    this.actionRequired,
  });
}

/// Extracts typed 428 payload when present, plus a legacy challenge string for
/// older backends / test doubles that only embed PASSKEY_CHALLENGE_REQUIRED.
_StepUpChallenge? _extractStepUpChallenge(Object error) {
  PasskeyActionRequired? action;
  String? errorCode;
  if (error is AppException) {
    action = PasskeyActionRequired.fromErrorPayload(error.data);
    errorCode = error.errorCode;
  } else if (error is Failure) {
    action = PasskeyActionRequired.fromErrorPayload(error.data);
    errorCode = error.errorCode;
  }
  if (errorCode == FinancialPaymentChallenge.errorCode &&
      action?.isFinancialApproval != true) {
    action = const PasskeyActionRequired(
      action: FinancialPaymentChallenge.action,
      reason: '',
      financialApprovalRequired: true,
    );
  }
  if (action?.isFinancialApproval == true) {
    // Malformed financial payloads reach the explicit rejection branch below;
    // do not extract login challenges from messages or mixed legacy fields.
    return _StepUpChallenge(
      legacyChallenge: action!.financialChallenge?.challengeId ??
          'invalid-financial-challenge',
      actionRequired: action,
    );
  }

  final legacyFromTyped = action?.legacyOrPasskeyChallenge;
  if (legacyFromTyped != null && legacyFromTyped.isNotEmpty) {
    return _StepUpChallenge(
      legacyChallenge: legacyFromTyped,
      actionRequired: action,
    );
  }

  final legacy = _extractPasskeyChallenge(error);
  if (legacy == null) {
    // Typed DEVICE_KEY-only 428 without PASSKEY hex: still usable.
    final deviceOnly = action?.challengeFor('DEVICE_KEY');
    if (deviceOnly != null && deviceOnly.isComplete) {
      return _StepUpChallenge(
        legacyChallenge: deviceOnly.challenge,
        actionRequired: action,
      );
    }
    return null;
  }
  return _StepUpChallenge(
    legacyChallenge: legacy,
    actionRequired: action,
  );
}

String? _extractPasskeyChallenge(Object error) {
  const marker = 'PASSKEY_CHALLENGE_REQUIRED:';
  final rawError = error.toString().trim();
  final candidates = <String>[rawError];

  if (error is AppException) {
    candidates.insert(0, error.message);
    _appendPasskeyChallengeCandidates(candidates, error.data);
  } else if (error is Failure) {
    candidates.insert(0, error.message);
    _appendPasskeyChallengeCandidates(candidates, error.data);
  }

  try {
    final decoded = jsonDecode(rawError);
    if (decoded is Map) {
      _appendPasskeyChallengeCandidates(candidates, decoded);
    }
  } catch (_) {}

  final hexPattern = RegExp(
    '${RegExp.escape(marker)}([0-9a-fA-F]+)',
  );

  for (final candidate in candidates) {
    final trimmedCandidate = candidate.trim();
    if (RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(trimmedCandidate)) {
      return trimmedCandidate;
    }

    final hexMatch = hexPattern.firstMatch(candidate);
    if (hexMatch != null) {
      return hexMatch.group(1);
    }

    final markerIndex = candidate.indexOf(marker);
    if (markerIndex < 0) {
      continue;
    }

    var challenge = candidate.substring(markerIndex + marker.length).trim();
    challenge = challenge.replaceFirst(RegExp(r"""^['"]+"""), '');
    challenge = challenge.replaceFirst(RegExp(r"""['",}\]\s]+$"""), '');

    if (challenge.isNotEmpty) {
      return challenge;
    }
  }

  return null;
}

void _appendPasskeyChallengeCandidates(List<String> candidates, Object? value) {
  if (value == null) {
    return;
  }

  if (value is Map) {
    for (final key in const [
      'challenge',
      'message',
      'error',
      'guidance',
      'errorCode',
      'code',
    ]) {
      final candidate = value[key]?.toString().trim();
      if (candidate != null && candidate.isNotEmpty) {
        candidates.add(candidate);
      }
    }
    // ApiResponse envelope often nests PasskeyActionRequiredDTO under data.
    _appendPasskeyChallengeCandidates(candidates, value['data']);
    return;
  }

  if (value is Iterable) {
    for (final item in value) {
      _appendPasskeyChallengeCandidates(candidates, item);
    }
    return;
  }

  final candidate = value.toString().trim();
  if (candidate.isNotEmpty) {
    candidates.add(candidate);
  }
}

/// Result of a local transactional signature.
///
/// [commitIfNeeded] must run only after the server accepts the assertion so the
/// local WebAuthn-style counter stays aligned with `passkey_credentials`.
class TransactionalPasskeyAssertion {
  final String json;
  final Future<void> Function()? commitOnSuccess;

  const TransactionalPasskeyAssertion({
    required this.json,
    this.commitOnSuccess,
  });

  Future<void> commitIfNeeded() async {
    final commit = commitOnSuccess;
    if (commit != null) {
      await commit();
    }
  }
}

/// Signs a KFE transactional challenge with the **authenticated** user's keys.
///
/// Historical bugs fixed here:
/// 1. Used username `'transaction'` so local material was never found.
/// 2. Device-key path reused the **passkey** challenge hex as `challengeId`
///    instead of fetching `/auth/device-key/challenge` (Redis `device_key_challenge`).
/// 3. Sovereign passkey counter was never committed after a successful tx, so the
///    next attempt replayed the same counter and the server answered AUTH_016 /
///    "passkey not linked" guidance.
///
/// Prefers device-key when enrolled.
///
/// Release N+2 (mobile tier A): no WebAuthn-shaped step-up fallback — user must
/// reconfigure Device Key if only a legacy sovereign key exists.
///
/// When [actionRequired] carries typed `challenges.DEVICE_KEY`, the FE signs
/// without an extra GET to `/auth/device-key/challenge` (release N 428).
Future<TransactionalPasskeyAssertion> buildTransactionalPasskeyAssertion({
  required Ref ref,
  required String challenge,
  PasskeyActionRequired? actionRequired,
}) async {
  final authState = ref.read(authControllerProvider);
  if (authState is! AuthAuthenticated) {
    throw const ServerException(
      message: 'Sessão inválida para assinar a transação.',
      errorCode: 'ERR_AUTH_SESSION_REQUIRED',
    );
  }

  final username = authState.user.username.trim();
  if (username.isEmpty) {
    throw const ServerException(
      message: 'Usuário inválido para assinar a transação.',
      errorCode: 'ERR_AUTH_USERNAME_REQUIRED',
    );
  }

  final deviceKey = DeviceKeyService.instance;
  if (actionRequired?.isFinancialApproval == true) {
    final financial = actionRequired!.financialChallenge;
    if (financial == null) {
      throw const ServerException(
        message:
            'Autorização financeira inválida. Atualize o aplicativo e tente novamente.',
        errorCode: 'ERR_KFE_PAYMENT_CHALLENGE_INVALID',
      );
    }
    final proof = await deviceKey.authenticateFinancial(
      challenge: financial,
      username: username,
    );
    return TransactionalPasskeyAssertion(
      json: jsonEncode(proof),
      commitOnSuccess: () => DeviceCredentialTelemetry.recordStepUp(
        kind: 'FINANCIAL_DEVICE_KEY',
        success: true,
      ),
    );
  }
  // Linux/desktop: auto-enroll Device Key on first custodial step-up when allowed
  // (local_auth is missing; app entry PIN already gated the session).
  if (!await deviceKey.hasRegisteredDeviceKey(username)) {
    await _tryAutoEnrollDeviceKey(ref: ref, username: username);
  }
  if (await deviceKey.hasRegisteredDeviceKey(username)) {
    final typed = actionRequired?.challengeFor('DEVICE_KEY');
    final DeviceKeyChallenge deviceChallenge;
    if (typed != null && typed.isComplete) {
      deviceChallenge = DeviceKeyChallenge(
        challengeId: typed.challengeId!,
        challenge: typed.challenge,
        expiresInSeconds: typed.expiresInSeconds ?? 90,
        onionServiceId: typed.onionServiceId ?? '',
        algorithm: typed.algorithm ?? 'Ed25519',
        canonicalization: typed.canonicalization ?? 'KEROSENE_JSON_V1',
      );
    } else {
      // Compat: older 428 bodies only had PASSKEY hex.
      deviceChallenge =
          await _fetchDeviceKeyAuthChallenge(ref: ref, username: username);
    }
    final assertion = await deviceKey.authenticate(
      challenge: deviceChallenge,
      username: username,
    );
    return TransactionalPasskeyAssertion(
      json: jsonEncode({
        'type': 'DEVICE_KEY',
        ...assertion,
      }),
      commitOnSuccess: () => DeviceCredentialTelemetry.recordStepUp(
        kind: 'DEVICE_KEY',
        success: true,
      ),
    );
  }

  // N+2: dual path removed on first-class platforms — no shaped fallback.
  if (await DeviceCredentialEnrollPolicy.requireDeviceKeyForStepUp()) {
    await DeviceCredentialTelemetry.recordStepUp(
      kind: 'WEBAUTHN_SHAPED',
      success: false,
    );
    throw const ServerException(
      message: DeviceCredentialEnrollPolicy.reconfigureRequiredMessage,
      errorCode: DeviceCredentialEnrollPolicy.reconfigureRequiredCode,
    );
  }

  final passkeyChallenge =
      actionRequired?.legacyOrPasskeyChallenge ?? challenge;
  final credential = await PasskeyService.instance.authenticate(
    challengeHex: passkeyChallenge,
    username: username,
  );
  return TransactionalPasskeyAssertion(
    json: jsonEncode(PasskeyService.toWirePayload(credential)),
    commitOnSuccess: () async {
      await PasskeyService.instance.commitAuthenticationCounter(credential);
      await DeviceCredentialTelemetry.recordStepUp(
        kind: 'WEBAUTHN_SHAPED',
        success: true,
      );
    },
  );
}

/// Best-effort Device Key enroll so Linux can complete KFE step-up without
/// local_auth. Failures are swallowed; caller falls through to other paths.
Future<void> _tryAutoEnrollDeviceKey({
  required Ref ref,
  required String username,
}) async {
  try {
    final caps = await DeviceCredentialCapabilitiesResolver.instance.resolve();
    if (!caps.canEnrollDeviceCredential) {
      return;
    }
    final start =
        await ref.read(authRepositoryProvider).deviceKeyRegisterStart();
    final challengeJson = start.fold((_) => null, (v) => v);
    if (challengeJson == null) return;

    final challenge = DeviceKeyChallenge.fromJson(challengeJson);
    final credential = await DeviceKeyService.instance.register(
      challenge: challenge,
      username: username,
      sessionId: '',
    );
    final finish = await ref
        .read(authRepositoryProvider)
        .deviceKeyRegisterFinish(credential);
    finish.fold((_) {}, (_) {
      // Bound locally for subsequent signs.
    });
  } catch (error) {
    debugPrint('DeviceKey auto-enroll skipped: $error');
  }
}

Future<DeviceKeyChallenge> _fetchDeviceKeyAuthChallenge({
  required Ref ref,
  required String username,
}) async {
  try {
    final response = await ref.read(apiClientProvider).get(
      AppConfig.authDeviceKeyChallenge,
      queryParameters: {'username': username},
    );
    final data = response.data;
    if (data is Map<String, dynamic>) {
      final challenge = DeviceKeyChallenge.fromJson(data);
      if (challenge.challengeId.isEmpty || challenge.challenge.isEmpty) {
        throw const ServerException(
          message: 'Challenge da device key incompleto.',
          errorCode: 'ERR_AUTH_DEVICE_KEY_INVALID_CHALLENGE',
        );
      }
      return challenge;
    }
    if (data is Map) {
      final challenge = DeviceKeyChallenge.fromJson(
        Map<String, dynamic>.from(data),
      );
      if (challenge.challengeId.isEmpty || challenge.challenge.isEmpty) {
        throw const ServerException(
          message: 'Challenge da device key incompleto.',
          errorCode: 'ERR_AUTH_DEVICE_KEY_INVALID_CHALLENGE',
        );
      }
      return challenge;
    }
    throw const ServerException(
      message: 'Não foi possível obter o challenge da device key.',
      errorCode: 'ERR_AUTH_DEVICE_KEY_INVALID_CHALLENGE',
    );
  } on AppException {
    rethrow;
  } catch (error) {
    throw ServerException(
      message:
          'Não foi possível obter o challenge da device key para assinar a transação.',
      errorCode: 'ERR_AUTH_DEVICE_KEY_CHALLENGE_FETCH',
      data: {'cause': error.toString()},
    );
  }
}

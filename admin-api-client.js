// Admin-only transport. LINE ID tokens are verified by admin-api on every request.
function createAdminApiClient(config, getShopId) {
  const transientCodes = new Set(['ADMIN_API_UNAVAILABLE', 'ADMIN_API_TIMEOUT', 'ADMIN_API_RESPONSE_INVALID',
    'ADMIN_API_HTTP_502', 'ADMIN_API_HTTP_503', 'ADMIN_API_HTTP_504']);

  async function send(payload, endpoint, token, shopId) {
    let response;
    try {
      response = await fetch(config.SUPABASE_URL + '/functions/v1/' + endpoint, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', apikey: config.SUPABASE_ANON_KEY, Authorization: 'Bearer ' + token },
        body: JSON.stringify({ ...payload, shop_id: shopId }),
        signal: AbortSignal.timeout(20000)
      });
    } catch (error) {
      throw new Error(error?.name === 'TimeoutError' ? 'ADMIN_API_TIMEOUT' : 'ADMIN_API_UNAVAILABLE');
    }
    const result = await response.json().catch(() => null);
    if (!response.ok) {
      const error = new Error(result?.code || 'ADMIN_API_HTTP_' + response.status);
      if (result?.code === 'BET_LIMIT') error.details = { min: result.min, max: result.max };
      throw error;
    }
    if (result?.ok !== true) throw new Error(result?.code || 'ADMIN_API_RESPONSE_INVALID');
    return result;
  }
  async function call(payload, endpoint = 'admin-api') {
    const token = liff.getIDToken();
    if (!token) throw new Error('LINE_AUTH_INVALID');
    const shopId = getShopId();
    try {
      return await send(payload, endpoint, token, shopId);
    } catch (error) {
      const canRetry = payload.action === 'access' || (payload.action === 'query' && payload.operation === 'select');
      if (!canRetry || !transientCodes.has(error.message)) throw error;
      await new Promise(resolve => setTimeout(resolve, 350));
      return send(payload, endpoint, token, shopId);
    }
  }

  function from(table) {
    const request = { action: 'query', table, operation: 'select', columns: '*', filters: [], orders: [] };
    let pending;
    const query = {
      select(columns = '*') { request.columns = columns; request.returning = true; return query; },
      update(values, { rejectionReason } = {}) {
        request.operation = 'update';
        request.values = values;
        if (rejectionReason !== undefined) request.rejection_reason = rejectionReason;
        return query;
      },
      insert(values) { request.operation = 'insert'; request.values = values; return query; },
      delete() { request.operation = 'delete'; return query; },
      order(column, options = {}) { request.orders.push({ column, ascending: options.ascending !== false }); return query; },
      limit(count) { request.limit = count; return query; },
      single() { request.single = true; return query; },
      then(resolve, reject) {
        const source = request.operation === 'select' ? 'query:' + table : '';
        pending ||= call(request).then(result => {
          if (source && typeof clearAdminApiReadError === 'function') clearAdminApiReadError(source);
          return { data: result.data, error: null };
        }).catch(error => {
          if (typeof showAdminApiError === 'function') showAdminApiError(error.message, source);
          throw error;
        });
        return pending.then(resolve, reject);
      }
    };
    for (const op of ['eq', 'neq', 'gte', 'lte', 'lt', 'like', 'in']) {
      query[op] = (column, value) => { request.filters.push({ op, column, value }); return query; };
    }
    return query;
  }
  return {
    from,
    correctTableCashBet: details => call({ action: 'table_correct_bet', ...details }),
    correctMcTableCashBet: details => call({ ...details, action: 'mc_correction' }, 'table-operations'),
    readCoverage: (roundId = '') => call({ action: 'coverage_read', round_id: roundId }),
    moveBackerFunds: details => call({ action: 'coverage_move', ...details }),
    setCoverageFund: details => call({ action: 'coverage_fund', ...details }),
    closeRoundWithCoverage: roundId => call({ action: 'round_close_with_coverage', round_id: roundId }),
    staffRoundReport: day => call({ action: 'daily_staff_round_report', day }),
    coverageReport: day => call({ action: 'coverage_report', day }),
    saveCashReserve: (day, cashFloat, cashAdded, revision) => call({
      action: 'coverage_report', day, save_cash_reserve: true, cash_float: cashFloat, cash_added: cashAdded, revision,
    }),
    bankerPayout: details => call({ action: 'banker_payout', ...details }),
    readStaffTableRoundTotals: roundId => call({ action: 'staff_table_round_totals', round_id: roundId }),
    setMemberWalletLimitPermission: (uid, allowed) => call({ action: 'staff_member_wallet_limit',
      operation: 'permission', member_uid: uid, allowed }),
    tableRoundLimit: (table, operation, limit) => call({ action: 'staff_table_round_limit',
      table_no: table, operation, limit }),
    readMemberWalletLimit: uid => call({ action: 'staff_member_wallet_limit', operation: 'read', member_uid: uid }),
    saveMemberWalletLimit: (uid, limit) => call({ action: 'staff_member_wallet_limit', operation: 'save',
      member_uid: uid, wallet_round_limit: limit }),
    readShopYouTubeChannel: () => call({ action: 'staff_shop_live_link', operation: 'read' }),
    saveShopYouTubeChannel: (channelId, liveUrl) => call({ action: 'staff_shop_live_link', operation: 'save', channel_id: channelId, live_url: liveUrl }),
    setRoundBetPause: details => call({ action: 'round_set_bet_pause', ...details }),
    openRound: () => call({ action: 'round_open' }),
    finalizeRound: (roundId, weight) => call({ action: 'round_finalize', round_id: roundId, weight }),
    manageStaffTable: details => call({ ...details, action: 'manage_table' }, 'table-operations'),
    listHiddenStaffTables: () => call({ action: 'hidden_tables' }, 'table-operations'),
    tableCashHistory: (table, day) => call({ action: 'history', table_no: table, day }, 'table-operations'),
    tableRoundSummary: roundId => call({ action: 'table_round_summary', round_id: roundId }),
    beginRoundSettlement: (roundId, weight, resolver) => call({
      action: 'round_begin_settlement', round_id: roundId, weight, resolver,
    }),
    finalizeBalancedRound: (roundId, weight) => call({ action: 'round_finalize_balanced', round_id: roundId, weight }),
    placeTableCashBet: details => call({ action: 'table_cash_bet', ...details }),
    setBoardPassword: password => call({ action: 'set_password', password }, 'mc-board'),
    createCashTables: (count, limit) => call({ action: 'table_bulk_create', count, cash_limit: limit }),
    tableGuest: details => call({ action: 'table_guest_manage', ...details }),
    tableQr: table => call({ action: 'table_qr', table_no: table }),
    recordTableCash: (table, type, amount, id) => call({
      action: 'table_cash_payment', table_no: table, type, amount, entry_id: id,
    }),
    walletBalanceAudit: (memberId, offset = 0, kind) => call({ action: 'wallet_balance_audit', member_id: memberId, offset, balance_kind: kind }),
    sendTableCashReport: (day, id, memberId, kind, handover) => call({ action: 'table_send_cash_report', day, delivery_id: id, member_id: memberId, balance_kind: kind, handover }),
    dailyReferralCommission: day => call({ action: 'daily_referral_commission', day }),
    tableCashReport: day => call({ action: 'table_cash_report', day }),
    approveWalletDeposit: requestId => call({ action: 'wallet_approve_deposit', request_id: String(requestId) }),
    approveWalletWithdrawal: (requestId, slip) => call({ action: 'wallet_approve_withdrawal', request_id: String(requestId), slip }),
    readWalletDepositHistory: offset => call({ action: 'wallet_deposit_history', offset }),
    openWalletDepositSlip: item => call({ action: 'wallet_deposit_history', item }),
    walletPayoutOutbox: () => call({ action: 'wallet_payout_outbox' }),
    openWalletNotice: requestId => call({ action: 'wallet_notice_open', request_id: requestId }),
    access: () => call({ action: 'access' }),
    issueStaffLineLink: () => call({ action: 'staff_line_link', operation: 'issue' }),
    membershipSummary: () => call({ action: 'membership_summary' })
  };
}

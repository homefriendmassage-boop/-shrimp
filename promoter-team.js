async function callPromoterTeamApi(shopId, action, operation, details = {}) {
  const token = liff.getIDToken();
  if (!token) throw new Error('LINE_AUTH_INVALID');
  const response = await fetch(APP_CONFIG.SUPABASE_URL + '/functions/v1/admin-api', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', apikey: APP_CONFIG.SUPABASE_ANON_KEY, Authorization: 'Bearer ' + token },
    body: JSON.stringify({ ...details, action, operation, shop_id: shopId }),
    signal: AbortSignal.timeout(12000)
  });
  const data = await response.json();
  if (!response.ok || !data.ok) throw new Error(data.code || 'TEAM_UNAVAILABLE');
  return data;
}

function mountPromoterTeam(panel, shopId, { admin = false, shopLogin = false } = {}) {
  const request = (operation, details = {}) => callPromoterTeamApi(shopId, 'promoter_team', operation, {
    ...details, promoter_portal: !admin, shop_login: shopLogin
  });
  const messages = {
    TEAM_PROMOTER_REQUIRED: 'กรุณาใช้รหัสสมาชิกที่มีสิทธิ์ Promoter และยัง Active ในร้านนี้',
    TEAM_LEADER_REQUIRED: 'กรุณาเลือก Promoter ที่ Active และได้รับสิทธิ์หัวหน้าทีมจาก Admin',
    TEAM_MEMBER_MUST_LEAVE: 'ให้ Admin นำบัญชีนี้ออกจากทีมเดิมก่อนสร้างทีมของตัวเอง',
    TEAM_SINGLE_LEVEL: 'เพิ่มตัวเองเป็นลูกทีมไม่ได้ และผู้แนะนำที่ดูแลลูกทีมอยู่แล้วเข้าทีมอื่นไม่ได้',
    TEAM_ADMIN_TRANSFER_REQUIRED: 'คนนี้อยู่ทีมอื่นแล้ว ให้ Admin เป็นผู้ย้ายทีม',
    TEAM_INVITE_UNAVAILABLE: 'สร้างลิงก์เชิญไม่สำเร็จ กรุณาลองใหม่',
    TEAM_REQUEST_INVALID: 'ไม่พบคำขอหรือบัญชีนี้ไม่มีสิทธิ์ดำเนินการ',
    TEAM_REQUEST_STALE: 'ทีมของผู้รับคำขอเปลี่ยนแล้ว ให้ Admin ปฏิเสธคำขอนี้แล้วส่งใหม่',
    TEAM_REQUEST_EXISTS: 'ผู้แนะนำคนนี้มีคำขอค้างอยู่ ให้ดำเนินการคำขอเดิมก่อน',
    TEAM_CONSENT_REQUIRED: 'สมาชิกต้องยินยอมก่อน และคำขอต้องยังรออนุมัติ',
    TEAM_RATE_INVALID: 'ตรวจยอดเป้าและโบนัสให้เรียงจากน้อยไปมาก ค่าแนะนำรวมต้องอยู่ในอัตราของร้าน',
    TEAM_ACCESS_REQUIRED: 'บัญชีนี้ไม่มีสิทธิ์จัดการทีมผู้แนะนำ',
    LINE_AUTH_INVALID: 'กรุณาเปิดหน้านี้ใหม่ผ่าน LINE'
  };
  const create = (tag, text) => {
    const element = document.createElement(tag);
    if (text) element.textContent = text;
    return element;
  };
  const button = (label, action, type = 'button') => {
    const control = create('button', label);
    control.className = 'btn ' + (admin ? 'btn-outline' : 'bg-pink');
    control.type = type;
    if (action) control.onclick = action;
    return control;
  };
  const field = (form, label, type, name, required = true) => {
    const group = create('label', label + ' ');
    const input = create('input');
    input.className = 'form-control';
    input.type = type;
    input.name = name;
    input.required = required;
    group.append(input);
    form.append(group);
    return input;
  };

  const status = create('p');
  status.setAttribute('role', 'status');
  const body = create('div');
  const money = value => Number(value).toLocaleString('th-TH', { style: 'currency', currency: 'THB' });
  const percent = value => Number((Number(value) * 100).toFixed(2));
  const rate = value => Math.round(Number(value) * 100) / 10000;
  let loading = false;
  let month;
  panel.append(status, body);

  async function run(operation = 'read', details = {}) {
    if (loading) return;
    loading = true;
    status.textContent = 'กำลังโหลดข้อมูลทีม…';
    try {
      const result = operation === 'read' ? null : await request(operation, details);
      const data = await request('read', { month });
      render(data);
      status.textContent = ({
        AwaitingConsent: 'ส่งคำขอแล้ว รอสมาชิกยินยอม',
        AwaitingApproval: 'ยินยอมแล้ว รอ Admin อนุมัติ',
        Approved: 'อนุมัติและผูกทีมแล้ว',
        Rejected: 'ปิดคำขอแล้ว'
      })[result?.state] || (result ? 'บันทึกแล้ว' : '');
    } catch (error) {
      status.textContent = messages[error.message] || 'เปิดข้อมูลทีมแนะนำไม่สำเร็จ กรุณาลองใหม่';
    } finally { loading = false; }
  }

  function render(data) {
    body.replaceChildren();
    // The old database attaches members immediately. Never submit a team
    // change from this page until the consent-enabled response is available.
    if (!Array.isArray(data.requests) || data.leader_selection_required !== true) {
      body.append(create('p', 'ระบบทีมกำลังรออัปเดตขั้นตอนยินยอม กรุณาติดต่อ Admin ของร้าน'));
      return;
    }
    const pending = data.requests;
    if (pending.length) body.append(create('h3', 'คำขอเข้าทีม'));
    for (const invite of pending) {
      const card = create('div');
      const member = invite.name || formatMemberCode(shopId, invite.member_id);
      const leader = invite.leader_name || formatMemberCode(shopId, invite.leader_id);
      card.append(create('strong', member + ' · ทีม ' + leader));
      card.append(create('p', (invite.state === 'AwaitingConsent' ? 'รอสมาชิกยินยอม' : 'รอ Admin อนุมัติ')
        + ' · ส่วนแบ่งปกติ ' + percent(invite.base_rate) + '%'));
      if (admin) card.append(create('p', 'ผู้แนะนำตอนสมัคร '
        + (invite.signup_referrer_id ? formatMemberCode(shopId, invite.signup_referrer_id) : 'ไม่มีข้อมูลในใบสมัคร')));
      if (invite.tiers.length) card.append(create('p', invite.tiers.map(tier => 'เกิน ' + money(tier.threshold)
        + ' เพิ่ม ' + percent(tier.extra_rate) + '%').join(' · ')));
      if (!admin && invite.recipient && invite.state === 'AwaitingConsent') {
        card.append(button('ยินยอมเข้าทีม', () => {
          if (confirm('ยินยอมเข้าทีม ' + leader + ' ตามส่วนแบ่งที่แสดง? บัญชี Promoter ใช้แนะนำเพื่อนและลงเล่นไม่ได้')) {
            void run('consent', { request_id: invite.id });
          }
        }), button('ไม่ยินยอม', () => {
          if (confirm('ปฏิเสธคำขอเข้าทีมนี้?')) void run('decline', { request_id: invite.id });
        }));
      }
      if (admin) {
        if (invite.state === 'AwaitingApproval') card.append(button('อนุมัติเข้าทีม', () => {
          if (confirm('อนุมัติให้ ' + member + ' เข้าทีม ' + leader + '?')) {
            void run('approve', { request_id: invite.id });
          }
        }));
        card.append(button('ปฏิเสธคำขอ', () => {
          if (confirm('ปฏิเสธคำขอเข้าทีมนี้?')) void run('reject', { request_id: invite.id });
        }));
      }
      body.append(card);
    }

    const monthForm = create('form');
    const monthField = field(monthForm, 'เดือนบัญชี', 'month', 'month');
    monthField.value = data.month.slice(0, 7);
    monthForm.append(button('ดูยอด', null, 'submit'));
    monthForm.onsubmit = event => {
      event.preventDefault();
      month = monthField.value + '-01';
      void run();
    };
    body.append(monthForm);
    const editingCurrentMonth = data.month === data.current_month;
    for (const row of data.rows) {
      const card = create('div');
      const memberLabel = row.name || formatMemberCode(shopId, row.member_id);
      const leaderLabel = row.leader_name || formatMemberCode(shopId, row.leader_id);
      card.append(create('strong', memberLabel + ' · ทีม ' + leaderLabel));
      card.append(create('p', 'ยอดเข้าเป้า ' + money(row.stake) + ' · ค่าแนะนำลูกทีม ' + money(row.base_amount)
        + ' · โบนัส ' + money(row.bonus_amount) + (row.leader_amount == null ? '' : ' · ส่วนหัวหน้า ' + money(row.leader_amount))));
      if (row.tiers.length) card.append(create('p', row.tiers.map(tier => 'เกิน ' + money(tier.threshold)
        + ' เพิ่ม ' + percent(tier.extra_rate) + '%').join(' · ')));
      if (row.pending_tiers) card.append(create('p', 'มีการตั้งขั้นโบนัสใหม่ เริ่ม ' + data.next_month + ' เวลา 06:00 น.'));
      if (editingCurrentMonth && row.current && (admin || (data.can_manage && row.leader_id === data.own_member_id))) {
        card.append(button('แก้ส่วนแบ่ง', () => fillAssignment(row)), button('นำออกจากทีม', () => {
          if (confirm('นำ ' + memberLabel + ' ออกจากทีมสำหรับลูกค้าใหม่?')) {
            void run('remove', { member_id: row.member_id });
          }
        }));
      }
      body.append(card);
    }

    if (!editingCurrentMonth) return;
    if (admin) {
      body.append(create('h3', 'หัวหน้าทีมที่เปิดใช้งาน'));
      if (data.leaders.length) {
        const list = create('ul');
        for (const leader of data.leaders) {
          list.append(create('li', (leader.name || 'Promoter') + ' · ' + formatMemberCode(shopId, leader.member_id)));
        }
        body.append(list);
      } else {
        body.append(create('p', 'ร้านนี้ยังไม่มีหัวหน้าทีมที่เปิดใช้งาน ให้เลือก Promoter หลักในส่วนกำหนดหัวหน้าทีมด้านล่าง'));
      }
      const leaderForm = create('form');
      leaderForm.className = 'form-group';
      leaderForm.append(create('h3', 'กำหนดหัวหน้าทีม'));
      const code = field(leaderForm, 'รหัส Promoter หลักของร้าน', 'text', 'leader');
      const choice = create('select');
      choice.className = 'form-control';
      choice.setAttribute('aria-label', 'สิทธิ์หัวหน้าทีม');
      for (const [value, text] of [['enable','เปิดสิทธิ์หัวหน้าทีม'],['disable','ปิดสิทธิ์หัวหน้าทีม']]) {
        const option = create('option', text);
        option.value = value;
        choice.append(option);
      }
      leaderForm.append(choice, button('บันทึกสิทธิ์หัวหน้าทีม', null, 'submit'));
      leaderForm.onsubmit = event => {
        event.preventDefault();
        const memberId = parseMemberCode(shopId, code.value);
        if (!memberId) { status.textContent = messages.TEAM_PROMOTER_REQUIRED; return; }
        if (choice.value === 'disable' && !confirm('ปิดสิทธิ์สร้างคำเชิญใหม่ของหัวหน้าทีมนี้?')) return;
        void run(choice.value, { member_id: memberId });
      };
      body.append(leaderForm);
      if (!data.leaders.length) return;
    } else if (!data.can_manage) {
      body.append(create('p', data.own_leader_id ? 'ผู้แนะนำร่วมทีม · รหัสหัวหน้าทีม ' + formatMemberCode(shopId,data.own_leader_id)
        : 'Promoter หลักของร้าน · Admin เป็นผู้กำหนดสิทธิ์หัวหน้าทีม'));
      return;
    }
    const form = create('form');
    form.className = admin ? 'form-group' : 'withdraw-form';
    form.append(create('h3', admin ? 'จัดหรือย้ายลูกทีม' : 'เพิ่มลูกทีมหรือตั้งส่วนแบ่ง'));
    const member = field(form, 'รหัสสมาชิก Promoter', 'text', 'member');
    member.placeholder = 'เช่น M0012';
    form.append(create('p', 'ใช้รหัสจากหน้าบัญชีของสมาชิกในร้านนี้ ใส่เฉพาะ M0012 หรือรหัสเต็มของร้านก็ได้'));
    let leader;
    if (admin) {
      leader = create('select');
      leader.className = 'form-control';
      leader.setAttribute('aria-label', 'หัวหน้าทีม');
      leader.required = true;
      const choose = create('option', 'เลือกหัวหน้าทีม');
      choose.value = '';
      leader.append(choose);
      for (const item of data.leaders) {
        const option = create('option', (item.name || item.member_id) + ' · ' + formatMemberCode(shopId, item.member_id));
        option.value = item.member_id;
        leader.append(option);
      }
      form.append(leader);
    }
    const base = field(form, 'ส่วนแบ่งปกติ (%)', 'number', 'base');
    base.min = '0';
    base.max = String(percent(data.shop_rate));
    base.step = '0.01';
    form.append(create('p', 'โบนัสคิดเฉพาะยอดเกินเป้า สูงสุด 3 ระดับ เริ่มเดือนใหม่วันที่ 1 เวลา 06:00 น.'));
    const tiers = Array.from({ length: 3 }, (_, i) => {
      const group = create('fieldset');
      group.append(create('legend', 'ขั้นที่ ' + (i + 1)));
      const threshold = field(group, 'ยอดเกิน (บาท)', 'number', 'threshold', false);
      const extra = field(group, 'โบนัสเพิ่ม (%)', 'number', 'extra', false);
      threshold.min = extra.min = '0.01';
      threshold.step = extra.step = '0.01';
      extra.max = String(percent(data.shop_rate));
      form.append(group);
      return { threshold, extra };
    });
    function fillAssignment(row) {
      member.value = formatMemberCode(shopId, row.member_id);
      if (leader) leader.value = row.leader_id;
      base.value = percent(row.base_rate);
      const schedule = row.pending_tiers ?? row.tiers;
      tiers.forEach(({ threshold, extra }, i) => {
        threshold.value = schedule[i]?.threshold ?? '';
        extra.value = schedule[i] ? percent(schedule[i].extra_rate) : '';
      });
      member.focus();
    }
    function readTerms() {
      if (!base.reportValidity()) return null;
      if (tiers.some(({ threshold, extra }) => Boolean(threshold.value) !== Boolean(extra.value)
        || !threshold.checkValidity() || !extra.checkValidity())) {
        status.textContent = 'กรอกยอดเป้าและเปอร์เซ็นต์โบนัสให้ครบในขั้นที่ใช้งาน';
        return null;
      }
      return { base_rate: rate(base.value), tiers: tiers.filter(({ threshold }) => threshold.value).map(({ threshold, extra }) => ({
        threshold: Number(threshold.value), extra_rate: rate(extra.value)
      })) };
    }

    if (!admin) {
      const output = create('input');
      output.type = 'url';
      output.className = 'form-control';
      output.readOnly = true;
      output.hidden = true;
      output.setAttribute('aria-label', 'ลิงก์เชิญสมาชิกใหม่');
      const expiry = create('p');
      const qr = create('div');
      qr.className = 'team-invite-qr';
      qr.setAttribute('role', 'img');
      qr.setAttribute('aria-label', 'QR สำหรับเชิญสมาชิกใหม่เข้าทีมผู้แนะนำ');
      qr.hidden = true;
      const copyInvite = button('คัดลอกลิงก์เชิญ', async () => {
        try {
          await navigator.clipboard.writeText(output.value);
          status.textContent = 'คัดลอกลิงก์แล้ว';
        } catch {
          output.focus();
          output.select();
          status.textContent = 'เลือกลิงก์แล้ว กรุณาคัดลอก';
        }
      });
      copyInvite.hidden = true;
      const issue = button('สร้าง QR และลิงก์เชิญเข้าทีม', async () => {
        const terms = readTerms();
        if (!terms || issue.disabled) return;
        issue.disabled = true;
        try {
          const invite = await callPromoterTeamApi(shopId, 'promoter_team_invite', 'issue', {
            ...terms, shop_login: shopLogin
          });
          const url = new URL(await configuredPlayerEntryUrl(shopId));
          url.searchParams.set('team_invite', invite.invite_id);
          output.value = url.href;
          expiry.textContent = 'ใช้ได้ครั้งเดียว · หมดอายุ ' + new Date(invite.expires_at).toLocaleString('th-TH', {
            timeZone: 'Asia/Bangkok'
          });
          output.hidden = copyInvite.hidden = false;
          qr.replaceChildren();
          qr.hidden = true;
          try {
            new QRCode(qr, { text: url.href, width: 200, height: 200 });
            qr.hidden = false;
          } catch { /* The copyable invite remains available. */ }
          status.textContent = qr.hidden ? 'สร้างลิงก์เชิญแล้ว · แสดง QR ไม่สำเร็จ' : 'สร้าง QR และลิงก์เชิญแล้ว';
        } catch (error) {
          status.textContent = messages[error.message] || 'สร้างลิงก์เชิญไม่สำเร็จ';
        } finally { issue.disabled = false; }
      });
      form.append(create('p', 'ตั้งส่วนแบ่งแล้วสร้าง QR ได้เลย สมาชิกใหม่เข้าทันที ส่วนสมาชิกเดิมกดยินยอมแล้วรอ Admin'),
        issue, qr, output, expiry, copyInvite);
    }
    form.append(create('p', 'สมาชิกเดิมต้องเป็น Promoter ที่ Active ก่อนส่งคำขอ แล้วจึงกดยินยอมและรอ Admin อนุมัติ'));
    form.append(button('ส่งคำขอหรือบันทึกส่วนแบ่งเดิม', null, 'submit'));
    form.onsubmit = event => {
      event.preventDefault();
      const memberId = parseMemberCode(shopId, member.value);
      if (!memberId) { status.textContent = messages.TEAM_PROMOTER_REQUIRED; return; }
      const terms = readTerms();
      if (!terms) return;
      if (!confirm('ยืนยันข้อมูลทีมและส่วนแบ่งสำหรับลูกค้าใหม่?')) return;
      void run('assign', { member_id: memberId, leader_id: leader?.value, ...terms });
    };
    body.append(form);
  }

  return { load: () => run() };
}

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
    PLAN_PROMOTERS_REQUIRED: 'ร้านนี้ต้องใช้แพ็กเกจ Pro เพื่อจัดทีมผู้แนะนำ',
    TEAM_PROMOTER_REQUIRED: 'กรุณาใช้รหัสสมาชิกที่มีสิทธิ์ Promoter และยัง Active ในร้านนี้',
    TEAM_LEADER_REQUIRED: 'ใช้บัญชี Promoter หลักของร้านที่ Active เพื่อจัดการทีม',
    TEAM_TRANSFER_SAME_LEADER: 'กรุณาเลือกหัวหน้าทีมปลายทางคนอื่น',
    TEAM_PROMOTER_CANNOT_JOIN: 'บัญชี Promoter เข้าทีมอื่นไม่ได้ ให้สมาชิกใหม่หรือผู้เล่นใช้ QR เชิญเข้าทีม',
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
    if (!Array.isArray(data.requests) || data.automatic_store_leaders !== true) {
      body.append(create('p', 'ระบบทีมกำลังรออัปเดตขั้นตอนยินยอม กรุณาติดต่อ Admin ของร้าน'));
      return;
    }
    const pending = data.requests;
    if (pending.length) body.append(create('h3', 'คำขอเข้าทีมและย้ายทีม'));
    for (const invite of pending) {
      const card = create('div');
      const member = invite.name || formatMemberCode(shopId, invite.member_id);
      const leader = invite.leader_name || formatMemberCode(shopId, invite.leader_id);
      card.append(create('strong', member + (invite.previous_leader_id ? ' · ย้ายไปทีม ' : ' · ทีม ') + leader));
      if (invite.previous_leader_id) card.append(create('p', 'รหัสหัวหน้าทีมเดิม ' + formatMemberCode(shopId, invite.previous_leader_id)));
      card.append(create('p', (invite.state === 'AwaitingConsent' ? 'รอสมาชิกยินยอม' : 'รอ Admin อนุมัติ')
        + ' · ส่วนแบ่งปกติ ' + percent(invite.base_rate) + '%'));
      if (admin) card.append(create('p', 'ผู้แนะนำตอนสมัคร '
        + (invite.signup_referrer_id ? formatMemberCode(shopId, invite.signup_referrer_id) : 'ไม่มีข้อมูลในใบสมัคร')));
      if (invite.tiers.length) card.append(create('p', invite.tiers.map(tier => 'เกิน ' + money(tier.threshold)
        + ' เพิ่ม ' + percent(tier.extra_rate) + '%').join(' · ')));
      if (!admin && invite.recipient && invite.state === 'AwaitingConsent') {
        if (invite.previous_leader_id && invite.eligible) card.append(button('ยินยอมย้ายทีม', () => {
          if (confirm('ยินยอมย้ายไปทีม ' + leader + ' ตามส่วนแบ่งที่แสดง? ลูกค้าที่ผูกไว้แล้วจะยังใช้ทีมเดิม')) {
            void run('consent', { request_id: invite.id });
          }
        }));
        card.append(button('ไม่ยินยอม', () => {
          if (confirm('ปฏิเสธคำขอเข้าทีมนี้?')) void run('decline', { request_id: invite.id });
        }));
      }
      if (admin) {
        if (invite.state === 'AwaitingApproval' && invite.eligible) card.append(button('อนุมัติเข้าทีม', () => {
          if (confirm('อนุมัติให้ ' + member + ' เข้าทีม ' + leader + '?')) {
            void run('approve', { request_id: invite.id });
          }
        }));
        if (!invite.eligible) card.append(create('p', 'คำขอนี้ไม่เข้าเงื่อนไขรับผู้เล่นเข้าทีม'));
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
        const destinations = data.leaders.filter(leader => leader.member_id !== row.leader_id);
        if (destinations.length) {
          const transferForm = create('form');
          const destination = create('select');
          destination.className = 'form-control';
          destination.required = true;
          destination.setAttribute('aria-label', 'หัวหน้าทีมปลายทาง');
          const label = create('option', 'เลือกทีมปลายทาง');
          label.value = '';
          destination.append(label);
          for (const leader of destinations) {
            const option = create('option', (leader.name || leader.member_id) + ' · ' + formatMemberCode(shopId, leader.member_id));
            option.value = leader.member_id;
            destination.append(option);
          }
          transferForm.append(destination, button('ส่งคำขอย้ายทีม', null, 'submit'));
          transferForm.onsubmit = event => {
            event.preventDefault();
            if (destination.value && confirm('ส่งคำขอให้ ' + memberLabel + ' ยินยอมก่อนที่ Admin จะอนุมัติ?')) {
              void run('transfer', { member_id: row.member_id, leader_id: destination.value });
            }
          };
          card.append(transferForm);
        }
        card.append(button('แก้ส่วนแบ่ง', () => fillAssignment(row)), button('นำออกจากทีม', () => {
          if (confirm('นำ ' + memberLabel + ' ออกจากทีมสำหรับลูกค้าใหม่?')) {
            void run('remove', { member_id: row.member_id });
          }
        }));
      }
      body.append(card);
    }

    if (!editingCurrentMonth) return;
    if (admin || !data.can_manage) {
      const exits = create('div');
      body.append(exits);
      mountPromoterExits(exits, shopId, { admin, shopLogin, leaders: data.leaders });
    }
    if (admin) {
      body.append(create('h3', 'หัวหน้าทีมที่เปิดใช้งาน'));
      if (data.leaders.length) {
        const list = create('ul');
        for (const leader of data.leaders) {
          list.append(create('li', (leader.name || 'Promoter') + ' · ' + formatMemberCode(shopId, leader.member_id)));
        }
        body.append(list);
      } else {
        body.append(create('p', 'ร้านนี้ยังไม่มี Promoter หลักที่ Active ให้ตั้งสิทธิ์ Promoter ในหน้าจัดการสมาชิก'));
      }
    } else if (!data.can_manage) {
      body.append(create('p', data.own_leader_id ? 'ผู้แนะนำร่วมทีม · รหัสหัวหน้าทีม ' + formatMemberCode(shopId,data.own_leader_id)
        : 'บัญชีผู้แนะนำร่วมทีม · กรุณาติดต่อ Admin หากต้องการเปลี่ยนสิทธิ์'));
      return;
    }
    const form = create('form');
    form.className = admin ? 'form-group' : 'withdraw-form';
    form.hidden = admin;
    const heading = create('h3', 'ตั้งส่วนแบ่งและโบนัสสำหรับลิงก์เชิญ');
    form.append(heading);
    let editingMember;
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
      editingMember = row;
      heading.textContent = 'แก้ส่วนแบ่ง · ' + formatMemberCode(shopId, row.member_id);
      form.hidden = save.hidden = false;
      base.value = percent(row.base_rate);
      const schedule = row.pending_tiers ?? row.tiers;
      tiers.forEach(({ threshold, extra }, i) => {
        threshold.value = schedule[i]?.threshold ?? '';
        extra.value = schedule[i] ? percent(schedule[i].extra_rate) : '';
      });
      base.focus();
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
      form.append(create('p', 'ตั้งส่วนแบ่งแล้วสร้าง QR ได้เลย สมาชิกใหม่เข้าทันที ผู้เล่นเดิมกดยินยอมแล้วรอ Admin อนุมัติ'),
        issue, qr, output, expiry, copyInvite);
    }
    const save = button('บันทึกส่วนแบ่งลูกทีม', null, 'submit');
    save.hidden = true;
    form.append(save);
    form.onsubmit = event => {
      event.preventDefault();
      if (!editingMember) return;
      const terms = readTerms();
      if (!terms) return;
      if (!confirm('ยืนยันข้อมูลทีมและส่วนแบ่งสำหรับลูกค้าใหม่?')) return;
      void run('assign', { member_id: editingMember.member_id, leader_id: editingMember.leader_id, ...terms });
    };
    body.append(form);
  }

  return { load: () => run() };
}

function mountPromoterExits(panel, shopId, { admin, shopLogin, leaders }) {
  const request = (operation, details = {}) => callPromoterTeamApi(shopId, 'promoter_exit', operation, {
    ...details, promoter_portal: !admin, shop_login: shopLogin
  });
  const money = amount => Number(amount).toLocaleString('th-TH', { style: 'currency', currency: 'THB' });
  const memberLabel = member => [member.name, formatMemberCode(shopId, member.member_id)].filter(Boolean).join(' · ');
  const create = (tag, label) => {
    const element = document.createElement(tag);
    element.textContent = label || '';
    return element;
  };
  const status = create('p');
  status.setAttribute('role', 'status');
  const content = create('div');
  panel.append(status, content);
  const messages = {
    EXIT_BALANCE_CHANGED: 'ยอดโบนัสเปลี่ยนแล้ว กรุณาโหลดยอดล่าสุดและตรวจอีกครั้ง',
    EXIT_WITHDRAWAL_PENDING: 'ยังมีรายการถอนโบนัสค้าง กรุณาจัดการให้เสร็จก่อนอนุมัติ',
    EXIT_ROUND_OPEN: 'รอให้รอบปัจจุบันปิดรับยอดก่อนอนุมัติ',
    EXIT_BILLS_PENDING: 'ยังมีบิลที่เกี่ยวข้องรอตัดผล กรุณาตัดผลก่อนอนุมัติ',
    EXIT_TEAM_CHANGED: 'หัวหน้าทีมล่าสุดเปลี่ยนแล้ว กรุณาปฏิเสธคำขอเดิมและให้สมาชิกส่งใหม่',
    EXIT_NO_RECIPIENT: 'หัวหน้าทีมล่าสุดไม่พร้อมรับยอด กรุณาติดต่อ Admin',
    EXIT_MEMBER_REQUEST_PENDING: 'ทีมนี้มีคำขอกลับเป็นผู้เล่นค้าง กรุณาจัดการคำขอก่อนปิดทีม',
    EXIT_TEAM_NOT_EMPTY: 'ให้ลูกทีมยินยอมและย้ายทีมครบก่อนปิดทีม',
    EXIT_TRANSFER_INVALID: 'ยอดโอนรวมต้องตรงกับยอดโบนัสคงเหลือ และผู้รับต้องเป็นหัวหน้าทีมที่ยัง Active',
    EXIT_ROUTES_REQUIRED: 'กรุณาระบุหัวหน้าทีมผู้รับช่วงลูกค้าเดิมให้ครบ'
  };
  let busy = false;
  const button = (label, action) => {
    const element = create('button', label);
    element.type = 'button';
    element.className = 'btn ' + (admin ? 'btn-outline' : 'bg-pink');
    element.onclick = async () => {
      if (busy) return;
      busy = true;
      element.disabled = true;
      status.textContent = '';
      try {
        await action();
      } catch (error) {
        status.textContent = messages[error.message] || 'ดำเนินการไม่สำเร็จ กรุณาลองใหม่';
      } finally {
        busy = false;
        element.disabled = false;
      }
    };
    return element;
  };

  async function load() {
    const data = await request('read');
    content.replaceChildren();
    if (!admin) {
      if (data.pending) {
        content.append(create('p', 'ส่งคำขอกลับเป็นผู้เล่นแล้ว รอ Admin ตรวจสอบ'));
      } else if (data.leader) {
        content.append(create('p', 'โบนัสคงเหลือ ' + money(data.balance) + ' · ผู้รับยอดคืน ' + memberLabel(data.leader)),
          button('ขอกลับเป็นผู้เล่น', async () => {
            if (!confirm('หากต้องการถอนโบนัส ให้ถอนตามกติกาก่อนส่งคำขอ เมื่อ Admin อนุมัติ ยอดที่เหลือทั้งหมดจะคืนให้ '
              + memberLabel(data.leader) + ' ยืนยันส่งคำขอหรือไม่?')) return;
            await request('submit', { expected_balance: Number(data.balance) });
            await load();
          }));
      } else {
        content.append(create('p', 'กรุณาติดต่อ Admin เพื่อตรวจสอบหัวหน้าทีมล่าสุดก่อนขอกลับเป็นผู้เล่น'));
      }
      return;
    }
    for (const item of data.requests) {
      const card = create('div');
      const details = { request_id: item.id, expected_balance: Number(item.balance) };
      card.append(create('p', memberLabel(item) + ' · คืนโบนัส ' + money(item.balance)
        + ' ให้ ' + memberLabel({ member_id: item.leader_id, name: item.leader_name })),
        button('อนุมัติกลับเป็นผู้เล่น', async () => {
          if (!confirm('อนุมัติและคืนยอด ' + money(item.balance) + ' ให้หัวหน้าทีม?')) return;
          await request('approve', details);
          await load();
          status.textContent = 'อนุมัติแล้ว';
        }),
        button('ปฏิเสธคำขอ', async () => {
          if (!confirm('ปฏิเสธคำขอกลับเป็นผู้เล่นของสมาชิกนี้?')) return;
          await request('reject', details);
          await load();
          status.textContent = 'ปฏิเสธคำขอแล้ว';
        }));
      content.append(card);
    }
    if (!data.requests.length) content.append(create('p', 'ยังไม่มีคำขอกลับเป็นผู้เล่น'));
  }

  panel.prepend(create('h3', admin ? 'คำขอกลับเป็นผู้เล่น' : 'กลับเป็นผู้เล่น'));
  panel.append(button('โหลดยอดล่าสุด', load));
  if (admin && leaders.length) {
    const closure = create('div');
    const result = create('div');
    const leaderSelect = create('select');
    leaderSelect.className = 'form-control';
    leaderSelect.setAttribute('aria-label', 'หัวหน้าทีมที่จะปิดทีม');
    leaderSelect.append(new Option('เลือกหัวหน้าทีม', ''), ...leaders.map(leader => new Option(memberLabel(leader), leader.member_id)));
    closure.append(create('h3', 'ปิดทีมและเปลี่ยนหัวหน้าทีมเป็นผู้เล่น'), leaderSelect,
      button('ตรวจยอดและลูกค้าเดิม', async () => {
        const memberId = leaderSelect.value;
        result.replaceChildren();
        if (!memberId) return;
        const preview = await request('read', { member_id: memberId });
        result.append(create('p', 'โบนัสคงเหลือ ' + money(preview.balance)));
        if (preview.has_members) {
          result.append(create('p', messages.EXIT_TEAM_NOT_EMPTY));
          return;
        }
        const destinations = leaders.filter(leader => leader.member_id !== memberId);
        const routes = new Map();
        const transfers = new Map();
        const uniqueMembers = new Map(preview.routes.map(row => [row.member_id, row]));
        for (const row of uniqueMembers.values()) {
          const label = create('label', 'ผู้รับช่วงลูกค้าเดิมของ ' + memberLabel(row));
          const choice = create('select');
          choice.className = 'form-control';
          choice.append(new Option('เลือกผู้รับช่วง', ''), ...destinations.map(leader => new Option(memberLabel(leader), leader.member_id)));
          label.append(choice);
          result.append(label);
          routes.set(row.member_id, choice);
        }
        if (Number(preview.balance) > 0) {
          for (const destination of destinations) {
            const label = create('label', 'ยอดโบนัสที่โอนให้ ' + memberLabel(destination));
            const amount = create('input');
            amount.className = 'form-control';
            amount.type = 'number';
            amount.min = '0';
            amount.step = '0.01';
            label.append(amount);
            result.append(label);
            transfers.set(destination.member_id, amount);
          }
        }
        result.append(button('ยืนยันปิดทีมและเปลี่ยนเป็นผู้เล่น', async () => {
          const amounts = Object.fromEntries(Array.from(transfers, ([id, element]) => [id, Number(element.value)])
            .filter(([, amount]) => amount !== 0));
          const successors = Object.fromEntries(Array.from(routes, ([id, element]) => [id, element.value]));
          if (!confirm('ยืนยันผู้รับช่วงและโอนโบนัส ' + money(preview.balance) + ' พร้อมเปลี่ยนสิทธิ์เป็นผู้เล่น?')) return;
          await request('close_team', { member_id: memberId, expected_balance: Number(preview.balance),
            routes: successors, transfers: amounts });
          Array.from(leaderSelect.options).find(option => option.value === memberId)?.remove();
          result.replaceChildren();
          status.textContent = 'ปิดทีมและเปลี่ยนสิทธิ์แล้ว';
        }));
      }), result);
    leaderSelect.onchange = () => result.replaceChildren();
    panel.append(closure);
  }
  void load().catch(() => { status.textContent = 'ข้อมูลคำขอกลับเป็นผู้เล่นยังเปิดไม่ได้'; });
}

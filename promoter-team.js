function mountPromoterTeam(panel, shopId, { admin = false, shopLogin = false } = {}) {
  const request = async (operation, details = {}) => {
    const token = liff.getIDToken();
    if (!token) throw new Error('LINE_AUTH_INVALID');
    const response = await fetch(APP_CONFIG.SUPABASE_URL + '/functions/v1/admin-api', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', apikey: APP_CONFIG.SUPABASE_ANON_KEY, Authorization: 'Bearer ' + token },
      body: JSON.stringify({ ...details, action: 'promoter_team', operation, shop_id: shopId,
        promoter_portal: !admin, shop_login: shopLogin }),
      signal: AbortSignal.timeout(12000)
    });
    const data = await response.json();
    if (!response.ok || !data.ok) throw new Error(data.code || 'TEAM_UNAVAILABLE');
    return data;
  };
  const messages = {
    TEAM_PROMOTER_REQUIRED: 'กรุณาใช้รหัสสมาชิกที่มีสิทธิ์ Promoter และยัง Active ในร้านนี้',
    TEAM_LEADER_REQUIRED: 'กรุณาเลือก Promoter ที่ Admin เปิดสิทธิ์หัวหน้าทีมแล้ว',
    TEAM_SINGLE_LEVEL: 'หัวหน้าทีมและลูกทีมต้องเป็นคนละบัญชี และระบบรองรับทีมย่อยหนึ่งชั้น',
    TEAM_ADMIN_TRANSFER_REQUIRED: 'คนนี้อยู่ทีมอื่นแล้ว ให้ Admin เป็นผู้ย้ายทีม',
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
      if (operation !== 'read') await request(operation, details);
      const data = await request('read', { month });
      panel.hidden = !admin && !data.can_manage && !data.rows.length;
      render(data);
      status.textContent = operation === 'read' ? '' : 'บันทึกแล้ว';
    } catch (error) {
      status.textContent = messages[error.message] || 'เปิดข้อมูลทีมแนะนำไม่สำเร็จ กรุณาลองใหม่';
    } finally { loading = false; }
  }

  function render(data) {
    body.replaceChildren();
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
      const promotion = create('form');
      const promoteMember = field(promotion, 'รหัสสมาชิก Promoter', 'text', 'member');
      const operation = create('select');
      operation.setAttribute('aria-label', 'สิทธิ์หัวหน้าทีม');
      for (const [value, label] of [['enable', 'เปิดสิทธิ์หัวหน้าทีม'], ['disable', 'ปิดสิทธิ์หัวหน้าทีม']]) {
        const option = create('option', label);
        option.value = value;
        operation.append(option);
      }
      promotion.append(operation, button('บันทึกสิทธิ์', null, 'submit'));
      promotion.onsubmit = event => {
        event.preventDefault();
        const member = parseMemberCode(shopId, promoteMember.value);
        if (!member) { status.textContent = messages.TEAM_PROMOTER_REQUIRED; return; }
        if (operation.value === 'disable' && !confirm('ปิดสิทธิ์หัวหน้าทีมและหยุดรับลูกค้าใหม่เข้าทีมนี้?')) return;
        void run(operation.value, { member_id: member });
      };
      body.append(promotion);
    }

    if (!admin && !data.can_manage) return;
    const form = create('form');
    form.className = admin ? 'form-group' : 'withdraw-form';
    form.append(create('h3', admin ? 'จัดหรือย้ายลูกทีม' : 'เพิ่มลูกทีมหรือตั้งส่วนแบ่ง'));
    const member = field(form, 'รหัสสมาชิก Promoter', 'text', 'member');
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
    form.append(button('บันทึกทีมและส่วนแบ่ง', null, 'submit'));
    form.onsubmit = event => {
      event.preventDefault();
      const memberId = parseMemberCode(shopId, member.value);
      if (!memberId) { status.textContent = messages.TEAM_PROMOTER_REQUIRED; return; }
      if (tiers.some(({ threshold, extra }) => Boolean(threshold.value) !== Boolean(extra.value))) {
        status.textContent = 'กรอกยอดเป้าและเปอร์เซ็นต์โบนัสให้ครบในขั้นที่ใช้งาน';
        return;
      }
      const schedule = tiers.filter(({ threshold }) => threshold.value).map(({ threshold, extra }) => ({
        threshold: Number(threshold.value), extra_rate: rate(extra.value)
      }));
      if (!confirm('บันทึกทีมและส่วนแบ่งสำหรับลูกค้าใหม่? ลูกค้าที่เคยผูกลิงก์ไว้ยังใช้ทีมเดิม')) return;
      void run('assign', { member_id: memberId, leader_id: leader?.value, base_rate: rate(base.value), tiers: schedule });
    };
    body.append(form);
  }

  return { load: () => run() };
}

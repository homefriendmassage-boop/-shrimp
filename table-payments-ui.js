function createTablePaymentsUi({ config, shopId, ledgerChanged, loadEndedRoundsForDay }) {
  const dialog = document.getElementById('tablePaymentDialog');
  const paymentForm = document.getElementById('tablePaymentForm');
  const allocations = document.getElementById('tablePaymentAllocations');
  const receipt = document.getElementById('tablePaymentProof');
  const camera = document.getElementById('tablePaymentCamera');
  const slipPreview = document.getElementById('tablePaymentSlipPreview');
  const rounds = document.getElementById('tablePaymentRound');
  const method = document.getElementById('tablePaymentMethod');
  const status = document.getElementById('tablePaymentStatus');
  const qr = document.getElementById('tablePaymentQr');
  const report = document.getElementById('tablePaymentReport');
  const reportDay = document.getElementById('tablePaymentReportDay');
  const reportRound = document.getElementById('tablePaymentReportRound');
  const reportRows = document.getElementById('tablePaymentReportRows');
  const reportStatus = document.getElementById('tablePaymentReportStatus');
  const proofPicker = document.getElementById('tablePaymentReimbursementProof');
  const errors = {
    TABLE_PAYMENT_UNAVAILABLE: 'ยังยืนยันผลการบันทึกไม่ได้ กรุณาตรวจประวัติก่อนลองใหม่',
    TABLE_PAYMENT_NOT_INSTALLED: 'ระบบแนบสลิปและเคลียร์รายพนักงานยังไม่ได้เปิดใช้',
    TABLE_PAYMENT_HTTP_404: 'ระบบแนบสลิปและเคลียร์รายพนักงานยังไม่ได้เปิดใช้',
    TABLE_PAYMENT_DUPLICATE: 'เลขอ้างอิงหรือภาพสลิปนี้ถูกบันทึกแล้ว',
    TABLE_PAYMENT_REVIEW_PENDING: 'พนักงานคนนี้ยังมีรายการรอตรวจในรอบนี้',
    TABLE_PAYMENT_RECONCILE_MISMATCH: 'ยอดนับจริงหรือรายการเปลี่ยนไป กรุณาตรวจยอดก่อนเคลียร์',
    TABLE_PAYMENT_INVALID: 'กรุณาตรวจรอบชั่ง วิธีรับ–จ่าย และยอดรายบิล',
    TABLE_PAYMENT_REFERENCE_REQUIRED: 'กรุณาระบุเลขอ้างอิงธนาคาร',
    CASH_AMOUNT_EXCEEDS_BALANCE: 'ยอดเกินยอดค้าง กรุณาตรวจยอดล่าสุด',
    CASH_TABLE_WAITING_RESULT: 'กรุณารอตัดผลก่อนบันทึกรับ–จ่าย',
    IMAGE_INVALID: 'กรุณาแนบ JPG, PNG หรือ WebP ขนาดไม่เกิน 4 MB',
    IMAGE_UNAVAILABLE: 'เปิดหรือบันทึกภาพสลิปไม่สำเร็จ',
    ADMIN_REQUIRED: 'บัญชีนี้ไม่มีสิทธิ์ทำรายการ',
    LINE_AUTH_INVALID: 'กรุณาเปิดหน้าแอดมินผ่าน LINE อีกครั้ง',
  };
  const baht = cents => (cents / 100).toLocaleString('th-TH', { style:'currency',currency:'THB' });
  const cents = value => Math.round(Number(value) * 100);
  const message = error => errors[error.message] || 'ทำรายการไม่สำเร็จ [' + error.message + ']';
  let opened;
  let retry;
  let reportRequest = 0;
  let previousReportDay = '';
  let reimbursement;
  let updating = false;
  let opening = false;

  async function request(action, payload = {}, image) {
    const token = liff.getIDToken();
    if (!token) throw new Error('LINE_AUTH_INVALID');
    const json = JSON.stringify({ ...payload, action, shop_id:shopId() });
    const headers = { apikey:config.SUPABASE_ANON_KEY,Authorization:'Bearer '+token };
    let body = json;
    if (image) {
      body = new FormData();
      body.set('payload',json);
      body.set('image',image);
    } else headers['Content-Type'] = 'application/json';
    const response = await fetch(config.SUPABASE_URL+'/functions/v1/table-payments',{
      method:'POST',headers,body,signal:AbortSignal.timeout(35000),
    }).catch(()=>{throw new Error('TABLE_PAYMENT_UNAVAILABLE');});
    const result = await response.json().catch(()=>null);
    if (!response.ok || !result?.ok) throw new Error(result?.code || 'TABLE_PAYMENT_HTTP_'+response.status);
    return result;
  }
  function replaceRounds(select, entries, value) {
    select.replaceChildren();
    for (const {round_id} of entries) select.add(new Option(round_id,round_id));
    if (entries.some(row=>row.round_id===value)) select.value=value;
  }
  function selectedAmounts() {
    return Array.from(allocations.querySelectorAll('input')).filter(input=>Number(input.value)>0)
      .map(input=>({table_no:input.dataset.table,amount:Number(input.value).toFixed(2)}));
  }
  function updatePayment() {
    if (!opened) return;
    const total = selectedAmounts().reduce((sum,row)=>sum+cents(row.amount),0);
    document.getElementById('tablePaymentTotal').textContent = baht(total);
    const transfer = method.value !== 'cash';
    document.getElementById('tablePaymentProofFields').hidden = !transfer;
    const showQr = method.value === 'transfer' && opened.direction === 'deposit';
    const qrNotice = document.getElementById('tablePaymentQrNotice');
    qrNotice.hidden = !showQr;
    qrNotice.textContent = opened.profile?.promptpay
      ? 'พร้อมเพย์ของร้าน · '+(opened.profile.account_name || '')
      : 'ร้านยังไม่มีพร้อมเพย์ที่ตั้งค่าไว้ กรุณาตรวจบัญชีร้านกับแคชเชียร์ก่อนให้ลูกค้าโอน';
    const qrReady = showPromptPayQr(qr,showQr ? opened.profile?.promptpay : null, String(total / 100));
    if (showQr && !qrReady && opened.profile?.promptpay && total > 0) {
      qrNotice.textContent = 'สร้าง QR ไม่สำเร็จ กรุณาเปิดรายการใหม่ หรือตรวจสอบพร้อมเพย์ของร้าน';
    }
  }

  const qrTestDialog = document.getElementById('tablePaymentQrTestDialog');
  const qrTestForm = document.getElementById('tablePaymentQrTestForm');
  const qrTestAmount = document.getElementById('tablePaymentQrTestAmount');
  const qrTestStatus = document.getElementById('tablePaymentQrTestStatus');
  const qrTestImage = document.getElementById('tablePaymentQrTestImage');
  const qrTestSubmit = qrTestForm.querySelector('button[type="submit"]');
  let qrTestRequest = 0;
  document.getElementById('tablePaymentQrTestOpen').onclick = () => {
    qrTestDialog.showModal();
  };
  function clearQrTest() {
    qrTestRequest++;
    qrTestSubmit.disabled = false;
    qrTestImage.replaceChildren();
    qrTestImage.hidden = true;
    qrTestStatus.textContent = '';
  }
  qrTestAmount.addEventListener('input', clearQrTest);
  qrTestDialog.addEventListener('close', clearQrTest);
  qrTestForm.addEventListener('submit', async event => {
    event.preventDefault();
    if (qrTestSubmit.disabled || !qrTestForm.reportValidity()) return;
    clearQrTest();
    const sequence = qrTestRequest;
    const amount = cents(qrTestAmount.value);
    qrTestSubmit.disabled = true;
    qrTestStatus.textContent = 'กำลังอ่านพร้อมเพย์ของร้าน…';
    try {
      const { profile } = await request('setup');
      if (sequence !== qrTestRequest || !qrTestDialog.open) return;
      if (!profile?.promptpay) {
        qrTestStatus.textContent = 'ร้านยังไม่ได้ตั้งเลขพร้อมเพย์สำหรับรับชำระ';
        return;
      }
      qrTestStatus.textContent = showPromptPayQr(qrTestImage, profile.promptpay, String(amount / 100))
        ? 'พร้อมเพย์ของร้าน · ' + (profile.account_name ? profile.account_name + ' · ' : '') + baht(amount)
        : 'สร้าง QR ไม่สำเร็จ กรุณาตรวจเลขพร้อมเพย์ที่ตั้งไว้';
    } catch (error) {
      if (sequence === qrTestRequest && qrTestDialog.open) qrTestStatus.textContent = message(error);
    } finally {
      if (sequence === qrTestRequest) qrTestSubmit.disabled = false;
    }
  });

  async function openPayment({ parent, desk, direction, amount, candidates, preferredRound, preferredMethod }) {
    if (dialog.open || opening) return;
    opening = true;
    let setup;
    try { setup = await request('setup'); }
    finally { opening = false; }
    if (!setup.rounds?.length) throw new Error('CASH_TABLE_WAITING_RESULT');
    if (!candidates.length) throw new Error('CASH_AMOUNT_EXCEEDS_BALANCE');
    opened = { parent, direction, profile:setup.profile };
    retry = null;
    paymentForm.reset();
    previewPaymentSlip(receipt, slipPreview);
    status.textContent = '';
    const directionLabel = direction === 'deposit' ? 'รับจากลูกค้า' : 'จ่ายให้ลูกค้า';
    document.getElementById('tablePaymentTitle').textContent =
      directionLabel + ' · ' + (parent.table_name || 'โต๊ะ '+parent.table_no);
    replaceRounds(rounds,setup.rounds,preferredRound);
    method.options[2].hidden = direction === 'deposit';
    method.options[2].disabled = direction === 'deposit';
    if (preferredMethod) method.value = preferredMethod;
    allocations.replaceChildren();
    for (const row of candidates) {
      const label = document.createElement('label');
      const pending = Math.abs(Number(row.credit));
      label.textContent = (row.table_name || (row.parent_table_no ? 'บิล '+row.table_no : 'โต๊ะ '+row.table_no))
        + ' · ' + directionLabel + ' ' + baht(cents(pending));
      const field = document.createElement('input');
      field.type='number'; field.min='0'; field.max=String(pending); field.step='0.01';
      field.inputMode='decimal'; field.className='form-control'; field.dataset.table=row.table_no;
      field.value = row.table_no === desk?.table_no ? String(amount ?? pending) : '';
      label.append(field);
      allocations.append(label);
    }
    document.getElementById('tablePaymentSelectAll').hidden = candidates.length < 2;
    updatePayment();
    dialog.showModal();
  }

  function setAmounts(all) {
    for (const input of allocations.querySelectorAll('input')) input.value = all ? input.max : '';
    updatePayment();
  }
  document.getElementById('tablePaymentSelectAll').onclick = () => setAmounts(true);
  document.getElementById('tablePaymentClearAmounts').onclick = () => setAmounts(false);
  allocations.addEventListener('input',updatePayment);
  method.addEventListener('change',updatePayment);
  receipt.addEventListener('change', () => {
    if (receipt.files[0]) camera.value = '';
    previewPaymentSlip(receipt.files[0] ? receipt : camera, slipPreview);
  });
  camera.addEventListener('change', () => {
    if (camera.files[0]) receipt.value = '';
    previewPaymentSlip(camera.files[0] ? camera : receipt, slipPreview);
  });
  dialog.addEventListener('close', () => {
    paymentForm.reset();
    previewPaymentSlip(receipt, slipPreview);
  });
  document.getElementById('tablePaymentDismiss').onclick = () => { if (!updating) dialog.close(); };
  dialog.addEventListener('cancel',event=>{if(updating) event.preventDefault();});
  paymentForm.addEventListener('submit',async event=>{
    event.preventDefault();
    if (!opened || updating) return;
    const amounts = selectedAmounts();
    if (!amounts.length) { status.textContent='กรุณาระบุยอดอย่างน้อยหนึ่งบิล'; return; }
    const button = document.getElementById('tablePaymentSubmit');
    const file = receipt.files[0] || camera.files[0];
    if (method.value !== 'cash' && (!file || file.size > 4194304)) {
      status.textContent=errors.IMAGE_INVALID;
      return;
    }
    const payload = {table_no:opened.parent.table_no,direction:opened.direction,method:method.value,
      round_id:rounds.value,allocations:amounts};
    const key = JSON.stringify([shopId(),payload,file?.name,file?.size,file?.lastModified]);
    if (retry?.key !== key) retry={key,id:crypto.randomUUID()};
    updating = button.disabled = true;
    status.textContent = 'กำลังบันทึกรายการ…';
    try {
      const result = await request('submit',{...payload,id:retry.id},method.value === 'cash' ? null : file);
      status.textContent = result.code === 'PENDING' ? 'ส่งให้แคชเชียร์ตรวจแล้ว ยอดโต๊ะยังค้างอยู่' : 'บันทึกรับ–จ่ายแล้ว';
      await ledgerChanged();
      dialog.close();
      retry = null;
      alert(result.code === 'PENDING' ? 'ส่งให้แคชเชียร์ตรวจแล้ว ยอดโต๊ะยังค้างอยู่' : 'บันทึกรับ–จ่ายแล้ว');
      if (report.open) void loadReport();
    } catch (error) { status.textContent=message(error); }
    finally { updating=button.disabled=false; }
  });

  const button = (label, handler) => {
    const node = document.createElement('button');
    node.type='button'; node.className='btn btn-outline'; node.textContent=label;
    node.onclick=async ()=>{
      node.disabled=true;
      try { await handler(); } catch (error) { reportStatus.textContent=message(error); }
      finally { node.disabled=false; }
    };
    return node;
  };
  function describe(entry) {
    const channel = {cash:'เงินสด',transfer:'เงินโอน',advance:'สำรองจ่าย'}[entry.method];
    return (entry.direction === 'deposit' ? 'รับ ' : 'จ่าย ') + channel+' '+baht(cents(entry.amount))
      +' · โต๊ะ '+entry.physical_table+' · '+entry.round_id;
  }
  function proofButton(path,label) {
    return button(label,async ()=>{
      const {url} = await request('image',{path});
      const image = document.getElementById('tablePaymentReportImage');
      image.src=url;
      image.hidden=false;
      image.scrollIntoView({block:'nearest'});
    });
  }
  function addEntry(list, entry) {
    const row=document.createElement('li');
    const time=new Date(entry.created_at).toLocaleTimeString('th-TH',{timeZone:'Asia/Bangkok',hour:'2-digit',minute:'2-digit'});
    row.textContent=time+' · '+describe(entry)+' · '+entry.actor_name+
      (entry.status === 'rejected' ? ' · ปฏิเสธแล้ว' : entry.cleared_at ? ' · เคลียร์แล้ว' : '');
    if (entry.allocations?.length > 1) {
      const split=document.createElement('small');
      split.textContent=entry.allocations.map(a=>'บิล '+a.table_no+' '+baht(cents(a.amount))).join(' · ');
      row.append(document.createElement('br'),split);
    }
    if (entry.image_path) row.append(proofButton(entry.image_path,'ดูสลิป'));
    if (entry.reimbursement_path) row.append(proofButton(entry.reimbursement_path,'หลักฐานโอนคืน'));
    if (entry.status==='pending') {
      if (entry.review_code) row.append(document.createTextNode(' ['+entry.review_code+']'));
      row.append(button('ยืนยันสลิป',async ()=>{
        const bank_ref=prompt('ตรวจยอดและบัญชีจากแอปธนาคารแล้ว กรอกเลขอ้างอิงธนาคาร');
        if (!bank_ref?.trim()) return;
        await request('approve',{id:entry.id,bank_ref});
        await ledgerChanged();
        await loadReport();
      }),button('ปฏิเสธ',async ()=>{
        if (!confirm('ปฏิเสธสลิปนี้? ยอดโต๊ะจะยังค้าง')) return;
        await request('reject',{id:entry.id});
        await loadReport();
      }));
    }
    if (entry.status==='posted' && entry.method==='advance' && !entry.reimbursed_at) {
      row.append(button('แนบหลักฐานโอนคืนพนักงาน',()=>{
        proofPicker.value='';
        reimbursement=entry;
        proofPicker.click();
      }));
    }
    list.append(row);
  }

  async function loadReport() {
    const requestId=++reportRequest;
    const day = reportDay.value || shopAccountingDay();
    const selected = previousReportDay === day ? reportRound.value : '';
    document.getElementById('tablePaymentReportDayLabel').textContent = 'แสดงรอบวันที่ ' + day;
    reportStatus.textContent='กำลังโหลด…';
    reportRound.disabled = true;
    reportRows.replaceChildren();
    document.getElementById('tablePaymentReportImage').hidden = true;
    try {
      const rounds = await loadEndedRoundsForDay(day);
      if (requestId!==reportRequest) return;
      replaceRounds(reportRound, rounds, selected);
      previousReportDay = day;
      if (!reportRound.value) {
        reportStatus.textContent = 'ยังไม่มีรอบที่ตัดผลแล้วในวันที่เลือก';
        return;
      }
      reportRound.disabled = false;
      const round = reportRound.value;
      const data = await request('report', { round_id: round });
      if (requestId!==reportRequest) return;
      const dayRounds = new Set(rounds.map(item => item.round_id));
      const pending = data.entries.filter(e => dayRounds.has(e.round_id) &&
        (e.status === 'pending' || (e.status === 'posted' && e.method === 'advance' && !e.reimbursed_at)));
      if (pending.length) {
        const title=document.createElement('h3'); title.textContent='รอตรวจสลิปและรอเบิกคืน';
        const list=document.createElement('ul');
        for (const entry of pending) addEntry(list,entry);
        reportRows.append(title,list);
      }
      const workers=new Map();
      const current=data.entries.filter(e=>e.round_id===round);
      const posted=current.filter(e=>e.status==='posted');
      const outstanding=posted.filter(e=>!e.cleared_at&&e.method==='cash');
      const received=posted.reduce((n,e)=>n+(e.direction==='deposit'?cents(e.amount):0),0);
      const paid=posted.reduce((n,e)=>n+(e.direction==='withdraw'?cents(e.amount):0),0);
      const total=document.createElement('p');
      const transfersIn=posted.filter(e=>e.method==='transfer'&&e.direction==='deposit').reduce((n,e)=>n+cents(e.amount),0);
      const advancesDue=posted.filter(e=>e.method==='advance'&&!e.reimbursed_at).reduce((n,e)=>n+cents(e.amount),0);
      total.textContent='รวมรับ '+baht(received)+' · รวมจ่าย '+baht(paid)+' · โอนเข้าร้าน '+baht(transfersIn)
        +' · ค้างเบิกคืน '+baht(advancesDue)+' · เงินสดสุทธิค้างเคลียร์ '
        +baht(outstanding.reduce((n,e)=>n+(e.direction==='deposit'?1:-1)*cents(e.amount),0));
      reportRows.append(total);
      for (const entry of current) {
        if (!workers.has(entry.actor_uid)) workers.set(entry.actor_uid,[]);
        workers.get(entry.actor_uid).push(entry);
      }
      for (const [staff_uid, entries] of workers) {
        const box=document.createElement('details');
        const title=document.createElement('summary');
        const uncleared=entries.filter(e=>e.status==='posted' && !e.cleared_at);
        const sum=(method,direction)=>entries.reduce((n,e)=>n+(e.status==='posted'&&e.method===method&&e.direction===direction?cents(e.amount):0),0);
        const cashNet=uncleared.reduce((n,e)=>n+(e.method==='cash'?(e.direction==='deposit'?1:-1)*cents(e.amount):0),0);
        const waiting=entries.some(e=>e.status==='pending');
        title.textContent=entries[0].actor_name+' · '+(waiting?'รอตรวจ':uncleared.length?'รอเคลียร์':entries.some(e=>e.cleared_at)?'เคลียร์แล้ว':'ไม่มีรายการให้เคลียร์');
        const amounts=document.createElement('p');
        amounts.textContent='รับสด '+baht(sum('cash','deposit'))+' · จ่ายสด '+baht(sum('cash','withdraw'))
          +' · รับโอน '+baht(sum('transfer','deposit'))+' · จ่ายโอน '+baht(sum('transfer','withdraw'))
          +' · สำรองจ่าย '+baht(sum('advance','withdraw'))+' · สดสุทธิค้างเคลียร์ '+baht(cashNet);
        const list=document.createElement('ul');
        for (const entry of entries) addEntry(list,entry);
        box.append(title,amounts,list);
        if (uncleared.length && !waiting) box.append(button('ยืนยันเคลียร์รอบนี้',async()=>{
          const counted_cash=prompt(cashNet<0
            ? 'กรอกยอดเงินสดคืนพนักงานเป็นค่าติดลบ เช่น -100'
            : 'กรอกยอดเงินสดสุทธิที่นับได้จริง (บาท)',(cashNet/100).toFixed(2));
          if (counted_cash === null) return;
          if (!/^-?\d{1,12}(?:\.\d{1,2})?$/.test(counted_cash.trim())) throw new Error('TABLE_PAYMENT_INVALID');
          const cleared=await request('clear',{round_id:round,staff_uid,counted_cash:counted_cash.trim(),entry_ids:uncleared.map(e=>e.id)});
          if (cleared.code === 'MISMATCH') {
            const difference=cents(cleared.difference);
            reportStatus.textContent='บันทึกยอด '+(difference<0?'ขาด ':'เกิน ')+baht(Math.abs(difference))+' · ยังไม่เคลียร์รอบนี้';
            return;
          }
          await loadReport();
        }));
        reportRows.append(box);
      }
      reportStatus.textContent=current.length?'':'ยังไม่มีรายการรับ–จ่ายในรอบนี้';
    } catch (error) {
      if (requestId===reportRequest) reportStatus.textContent=message(error);
    }
  }
  proofPicker.addEventListener('change',async()=>{
    const entry=reimbursement;
    const file=proofPicker.files[0];
    if (!entry || !file) return;
    const bank_ref=prompt('เลขอ้างอิงสลิปที่โอนคืนพนักงาน');
    if (!bank_ref?.trim()) return;
    try {
      reportStatus.textContent='กำลังบันทึกหลักฐานโอนคืน…';
      await request('reimburse',{id:entry.id,bank_ref},file);
      await loadReport();
    } catch (error) { reportStatus.textContent=message(error); }
  });
  report.addEventListener('toggle',()=>{if(report.open) void loadReport();});
  reportDay.addEventListener('change', loadReport);
  document.getElementById('tablePaymentReportToday').onclick = () => {
    reportDay.value = '';
    void loadReport();
  };
  reportRound.addEventListener('change',loadReport);
  document.getElementById('tablePaymentReportReload').onclick=loadReport;
  return {openPayment,message};
}

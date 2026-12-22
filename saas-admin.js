const planLabels = { free: 'Free', starter: 'Starter', basic: 'Basic', pro: 'Pro' };
const standardMonthlyPrices = { starter: 990, basic: 1490, pro: 2490 };

export function saasPlanLabel(code) {
  if (code === 'free') return 'Free · ฿0 (ทดลองใช้)';
  if (!Object.hasOwn(planLabels, code)) return 'ยังไม่มีแพ็กเกจ';
  const amount = standardMonthlyPrices[code];
  return planLabels[code] + ' · ฿' + Number(amount).toLocaleString('th-TH') + '/เดือน';
}

export function filterSaasShops(entries, status, plan) {
  return entries.filter(shop => {
    const active = String(shop.status).toLowerCase() === 'active';
    const planCode = shop.current_plan || shop.requested_plan;
    return (!status || status === (active ? 'active' : 'inactive')) &&
      (!plan || plan === (Object.hasOwn(planLabels, planCode) ? planCode : 'none'));
  });
}

export function parseCameraVideoId(value) {
  if (!value) return '';
  try {
    const url = new URL(value);
    if (url.protocol !== 'https:') return null;
    const id = url.hostname === 'youtu.be' ? url.pathname.slice(1)
      : ['youtube.com', 'www.youtube.com', 'm.youtube.com'].includes(url.hostname)
        ? url.pathname === '/watch' ? url.searchParams.get('v') : /^\/live\/([\w-]+)\/?$/.exec(url.pathname)?.[1]
        : null;
    return /^[A-Za-z0-9_-]{11}$/.test(id ?? '') ? id : null;
  } catch { return null; }
}

export async function mountSaasAdmin() {
  document.title = 'แอดมิน SaaS · บ่อกุ้ง';
  const shell = document.createElement('div');
  const view = shell.attachShadow({ mode: 'open' });
  view.innerHTML = `<style>
    :host { color-scheme: dark; font: 16px/1.5 system-ui, sans-serif; background: #131620; color: #f8fafc; }
    * { box-sizing: border-box; }
    [hidden] { display: none !important; }
    :host { display: flow-root; min-height: 100vh; }
    main { width: min(100% - 32px, 680px); margin: 40px auto; }
    header { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 12px; }
    h1 { font-size: clamp(1.5rem, 5vw, 2rem); margin: 0; }
    h2, p { margin: 0; }
    #status { color: #bec9db; margin: 16px 0; }
    #filters { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 12px; }
    label { display: grid; gap: 4px; }
    select { min-height: 44px; width: 100%; border: 1px solid #657084; border-radius: 8px; padding: 8px; background: #252e40; color: inherit; font: inherit; }
    #count { color: #bec9db; margin-top: 12px; }
    #shops { display: grid; gap: 12px; padding: 0; list-style: none; }
    li { display: grid; grid-template-columns: 1fr auto; gap: 16px; align-items: center; padding: 16px; border-radius: 12px; border: 1px solid #343d50; background: #1d2230; }
    li h2 { font-size: 1.1rem; overflow-wrap: anywhere; }
    li p { color: #bec9db; font-size: .9rem; }
    .active { color: #89e7b4; }
    button { min-height: 44px; padding: 8px 14px; border: 1px solid #657084; border-radius: 8px; background: #252e40; color: inherit; font: inherit; cursor: pointer; }
    button[data-opening="true"] { background: #155c3c; border-color: #26875a; }
    .shop-actions { display: flex; gap: 8px; flex-wrap: wrap; }
    .shop-actions a { min-height: 44px; display: inline-flex; align-items: center; padding: 8px 14px; border: 1px solid #657084; border-radius: 8px; color: inherit; text-decoration: none; }
    #camera-dialog { width: min(92vw, 520px); border: 1px solid #657084; border-radius: 12px; background: #1d2230; color: inherit; }
    #camera-dialog form { display: grid; gap: 12px; }
    #camera-dialog input { min-height: 44px; width: 100%; padding: 8px; font: inherit; border: 1px solid #657084; border-radius: 8px; background: #131620; color: inherit; }
    #camera-dialog p { overflow-wrap: anywhere; }
    button:disabled { opacity: .65; cursor: wait; }
    @media (max-width: 430px) { li { grid-template-columns: 1fr; gap: 10px; } }
  </style>
  <main>
    <header>
      <h1>แอดมิน SaaS · เปิด–ปิดร้าน</h1>
      <button id="refresh" type="button" hidden>รีเฟรชรายการ</button>
    </header>
    <p id="status" role="status">กำลังตรวจสิทธิ์แอดมินแพลตฟอร์ม…</p>
    <div id="filters" hidden>
      <label>สถานะร้าน
        <select id="shop-status">
          <option value="">ทุกสถานะ</option>
          <option value="active">เปิดบริการ</option>
          <option value="inactive">ปิดบริการ</option>
        </select>
      </label>
      <label>แพ็กเกจ
        <select id="shop-plan">
          <option value="">ทุกแพ็กเกจ</option>
          <option value="free">${saasPlanLabel('free')}</option>
          <option value="starter">${saasPlanLabel('starter')}</option>
          <option value="basic">${saasPlanLabel('basic')}</option>
          <option value="pro">${saasPlanLabel('pro')}</option>
          <option value="none">ยังไม่มีแพ็กเกจ</option>
        </select>
      </label>
    </div>
    <p id="count" role="status" hidden></p>
    <ul id="shops" aria-label="ร้านในแพลตฟอร์ม" hidden></ul>
    <dialog id="camera-dialog" aria-labelledby="camera-title">
      <form id="camera-form">
        <h2 id="camera-title">ตั้งค่ากล้อง</h2>
        <label>ชื่อกล้อง <input name="camera_name" required maxlength="80"></label>
        <label>YouTube Channel ID <input name="channel_id" required pattern="UC[A-Za-z0-9_\\-]{22}" autocomplete="off"></label>
        <label>ลิงก์ไลฟ์สด (ถ้ามี) <input name="live_url" type="url" placeholder="https://youtube.com/live/…"></label>
        <a id="camera-open" target="_blank" rel="noopener">เปิดหน้ากล้องของร้าน</a>
        <p id="camera-result" role="status"></p>
        <div class="shop-actions">
          <button id="camera-save" type="submit">บันทึก</button>
          <button id="camera-close" type="button">ปิด</button>
        </div>
      </form>
    </dialog>
  </main>`;
  document.body.replaceChildren(shell);

  const statusText = view.getElementById('status');
  const shops = view.getElementById('shops');
  const refresh = view.getElementById('refresh');
  const filters = view.getElementById('filters');
  const statusFilter = view.getElementById('shop-status');
  const planFilter = view.getElementById('shop-plan');
  const count = view.getElementById('count');
  let allShops = [];
  let busy = false;

  async function request(action, details = {}) {
    const token = liff.getIDToken();
    if (!token) throw new Error('LINE_AUTH_INVALID');
    let response;
    try {
      response = await fetch(APP_CONFIG.SUPABASE_URL + '/functions/v1/admin-api', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          apikey: APP_CONFIG.SUPABASE_ANON_KEY,
          Authorization: 'Bearer ' + token,
        },
        body: JSON.stringify({ action, ...details }),
        signal: AbortSignal.timeout(20000),
      });
    } catch (error) {
      throw new Error(error?.name === 'TimeoutError' ? 'ADMIN_API_TIMEOUT' : 'ADMIN_API_UNAVAILABLE');
    }
    const data = await response.json().catch(() => null);
    if (!response.ok) throw new Error(data?.code || 'ADMIN_API_HTTP_' + response.status);
    if (data?.ok !== true) throw new Error(data?.code || 'ADMIN_API_RESPONSE_INVALID');
    return data;
  }

  async function readShopPortal() {
    try {
      return await request('platform_shop_portal');
    } catch (error) {
      const transient = ['ADMIN_API_TIMEOUT', 'ADMIN_API_UNAVAILABLE', 'ADMIN_API_HTTP_502',
        'ADMIN_API_HTTP_503', 'ADMIN_API_HTTP_504'].includes(error.message);
      if (!transient) throw error;
      return request('platform_shop_portal');
    }
  }

  const cameraDialog = view.getElementById('camera-dialog');
  const cameraForm = view.getElementById('camera-form');
  const cameraSave = view.getElementById('camera-save');
  const cameraResult = view.getElementById('camera-result');
  let cameraShop;
  let cameraRequest = 0;
  const cameraErrors = {
    SHOP_CAMERA_UNAVAILABLE: 'ระบบตั้งค่ากล้องยังไม่พร้อม กรุณาตรวจการติดตั้ง SQL',
    INVALID_ACTION: 'กรุณาอัปเดต admin-api ก่อนใช้งานตั้งค่ากล้อง',
    PLATFORM_ADMIN_REQUIRED: 'บัญชีนี้ไม่มีสิทธิ์ตั้งค่ากล้องของแพลตฟอร์ม',
    SHOP_CAMERA_INVALID: 'กรุณาตรวจชื่อกล้อง รหัสช่อง และลิงก์ไลฟ์',
  };
  view.getElementById('camera-close').onclick = () => cameraDialog.close();
  cameraDialog.addEventListener('close', () => { cameraRequest++; });

  async function openCameraSettings(shop) {
    const version = ++cameraRequest;
    cameraShop = shop.shop_id;
    cameraForm.reset();
    view.getElementById('camera-title').textContent = 'ตั้งค่ากล้อง · ' + (shop.shop_name || cameraShop);
    const link = new URL('https://liff.line.me/2012751848-Keq1lYzM');
    link.search = new URLSearchParams({ site: cameraShop, cam: '0' });
    view.getElementById('camera-open').href = link.href;
    cameraSave.disabled = true;
    cameraResult.textContent = 'กำลังโหลด…';
    cameraDialog.showModal();
    try {
      const { camera } = await request('platform_shop_camera', { target_shop_id: cameraShop, operation: 'read' });
      if (version !== cameraRequest || !cameraDialog.open) return;
      cameraForm.elements.camera_name.value = camera?.camera_name || 'กล้องบ่อกุ้ง';
      cameraForm.elements.channel_id.value = camera?.channel_id || '';
      cameraForm.elements.live_url.value = camera?.live_video_id ? 'https://www.youtube.com/live/' + camera.live_video_id : '';
      cameraResult.textContent = '';
      cameraSave.disabled = false;
    } catch (error) {
      if (version === cameraRequest && cameraDialog.open) cameraResult.textContent =
        cameraErrors[error.message] || 'โหลดค่ากล้องไม่สำเร็จ กรุณาลองใหม่';
    }
  }

  cameraForm.addEventListener('submit', async event => {
    event.preventDefault();
    if (cameraSave.disabled) return;
    const videoId = parseCameraVideoId(cameraForm.elements.live_url.value.trim());
    if (videoId === null) {
      cameraResult.textContent = 'กรุณาใช้ลิงก์ดูไลฟ์จากปุ่มแชร์ใน YouTube';
      return;
    }
    const version = cameraRequest;
    cameraSave.disabled = true;
    cameraResult.textContent = 'กำลังบันทึก…';
    try {
      await request('platform_shop_camera', {
        target_shop_id: cameraShop, operation: 'save',
        camera_name: cameraForm.elements.camera_name.value,
        channel_id: cameraForm.elements.channel_id.value, live_video_id: videoId,
      });
      if (version === cameraRequest && cameraDialog.open) cameraResult.textContent = 'บันทึกค่ากล้องแล้ว';
    } catch (error) {
      if (version === cameraRequest && cameraDialog.open) cameraResult.textContent =
        cameraErrors[error.message] || 'บันทึกไม่สำเร็จ กรุณาลองใหม่';
    } finally {
      if (version === cameraRequest && cameraDialog.open) cameraSave.disabled = false;
    }
  });

  function renderShops() {
    const entries = filterSaasShops(allShops, statusFilter.value, planFilter.value);
    count.textContent = entries.length
      ? `แสดง ${entries.length} จาก ${allShops.length} ร้าน`
      : allShops.length ? 'ไม่มีร้านตรงกับตัวกรอง' : 'ยังไม่มีร้านในแพลตฟอร์ม';
    shops.replaceChildren();
    for (const shop of entries) {
      const active = String(shop.status).toLowerCase() === 'active';
      const row = document.createElement('li');
      const details = document.createElement('div');
      const name = document.createElement('h2');
      name.textContent = shop.shop_name || shop.shop_id;
      const state = document.createElement('p');
      const label = document.createElement('span');
      label.textContent = active ? 'เปิดบริการ' : 'ปิดบริการ';
      label.classList.toggle('active', active);
      const planCode = shop.current_plan || shop.requested_plan;
      const planLabel = Object.hasOwn(planLabels, planCode) ? planLabels[planCode] : 'ยังไม่มีแพ็กเกจ';
      state.append(shop.shop_id + ' · ', label, ' · ' + planLabel);
      if (!shop.current_plan && ['starter', 'basic', 'pro'].includes(planCode)) state.append(' (ที่สมัคร)');
      const deadline = shop.current_plan ? shop.paid_until : planCode === 'free' ? shop.trial_ends_at : null;
      if (Number.isFinite(Date.parse(deadline))) {
        const date = new Date(deadline).toLocaleString('th-TH', {
          dateStyle: 'medium', timeStyle: 'short', timeZone: 'Asia/Bangkok',
        });
        const period = shop.current_plan ? 'รอบชำระ' : 'ช่วงทดลอง';
        state.append(' · ' + period + (Date.parse(deadline) > Date.now() ? ' สิ้นสุด ' : ' สิ้นสุดแล้ว ') + date + ' น.');
      } else if (planCode === 'free') {
        state.append(' · ยังไม่มีวันสิ้นสุดทดลอง');
      }
      if (shop.branch_pending) state.append(' · มีคำขอเปิดสาขา');
      details.append(name, state);
      const control = document.createElement('button');
      control.type = 'button';
      control.dataset.opening = String(!active);
      control.textContent = active ? 'ปิดบริการร้าน' : 'เปิดบริการร้าน';
      control.addEventListener('click', () => {
        if (busy || !confirm(control.textContent + ' ' + name.textContent + ' (' + shop.shop_id + ') ใช่ไหมครับ')) return;
        loadShops(shop, !active);
      });
      const actions = document.createElement('div');
      actions.className = 'shop-actions';
      const settings = document.createElement('a');
      settings.href = 'shop-create.html?saas_shop=' + encodeURIComponent(shop.shop_id);
      settings.textContent = 'รายละเอียดการเปิด–ปิดระบบ';
      const notices = document.createElement('a');
      notices.href = settings.href + '&notice=1';
      notices.textContent = 'ตั้งแจ้งเตือน LINE';
      const reset = document.createElement('a');
      reset.href = settings.href + '&reset_finance=1';
      reset.textContent = 'รีเซ็ตยอดทดสอบ';
      const camera = document.createElement('button');
      camera.type = 'button';
      camera.textContent = 'ตั้งค่ากล้อง';
      camera.onclick = () => void openCameraSettings(shop);
      actions.append(control, settings, camera, notices, reset);
      row.append(details, actions);
      shops.append(row);
    }
    shops.hidden = false;
  }

  async function loadShops(target, enabled) {
    if (busy) return;
    busy = true;
    refresh.disabled = statusFilter.disabled = planFilter.disabled = true;
    for (const button of shops.querySelectorAll('button')) button.disabled = true;
    let resultMessage = '';
    statusText.textContent = target ? 'กำลังบันทึกสถานะของ ' + target.shop_id + '…' : 'กำลังโหลดสถานะร้าน…';
    try {
      if (target) {
        try {
          await request('platform_shop_control', {
            target_shop_id: target.shop_id, setting: 'service_enabled', enabled,
          });
          resultMessage = (enabled ? 'เปิดบริการ ' : 'ปิดบริการ ') + target.shop_id + ' แล้ว';
        } catch (error) {
          if (['PLATFORM_ADMIN_REQUIRED', 'LINE_AUTH_INVALID'].includes(error.message)) throw error;
          resultMessage = error.message === 'SHOP_OR_OA_NOT_READY'
            ? 'ร้านนี้ยังไม่พร้อมเปิดบริการ กรุณาตรวจการเชื่อมต่อ LINE OA'
            : 'ยืนยันผลการบันทึกไม่ได้ กรุณาตรวจสถานะล่าสุดก่อนทำซ้ำ';
        }
      }
      const data = await readShopPortal();
      if (data.can_invite !== true) throw new Error('PLATFORM_ADMIN_REQUIRED');
      allShops = data.platform_shops ?? [];
      renderShops();
      filters.hidden = count.hidden = false;
      statusText.textContent = resultMessage;
    } catch (error) {
      shops.replaceChildren();
      shops.hidden = filters.hidden = count.hidden = true;
      const denied = error.message === 'PLATFORM_ADMIN_REQUIRED';
      refresh.hidden = denied;
      const messages = {
        PLATFORM_ADMIN_REQUIRED: 'บัญชี LINE นี้ไม่มีสิทธิ์แอดมินแพลตฟอร์ม',
        LINE_AUTH_INVALID: 'กรุณาเปิดลิงก์นี้ใน LINE เพื่อเข้าสู่ระบบใหม่',
        ADMIN_API_HTTP_402: 'Supabase จำกัดคำขอ กรุณาตรวจสถานะใน Billing',
        ADMIN_API_TIMEOUT: 'ระบบแอดมินตอบกลับช้า กรุณารีเฟรชรายการ',
        ADMIN_API_UNAVAILABLE: 'เชื่อมต่อระบบแอดมินไม่สำเร็จ กรุณารีเฟรชรายการ',
        SHOP_PORTAL_UNAVAILABLE: 'ระบบแอดมินโหลดข้อมูลร้านไม่สำเร็จ กรุณาตรวจ Logs ของ admin-api',
      };
      const code = /^[A-Z][A-Z0-9_]{1,79}$/.test(error.message) ? error.message : 'UNKNOWN_ERROR';
      statusText.textContent = (Object.hasOwn(messages, code) ? messages[code] : 'โหลดสถานะล่าสุดไม่สำเร็จ')
        + ' [' + code + ']';
    } finally {
      busy = false;
      refresh.disabled = statusFilter.disabled = planFilter.disabled = false;
    }
  }

  statusFilter.addEventListener('change', renderShops);
  planFilter.addEventListener('change', renderShops);
  refresh.addEventListener('click', () => loadShops());
  refresh.hidden = false;
  await loadShops();
}

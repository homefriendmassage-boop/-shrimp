import { formatMemberCode } from '../_shared/member-code.mjs';
import { readShopPlayerOverride, shopPlayerChannel, shopPlayerUrl } from '../_shared/shop-player-login.mjs';
import { createClient } from "npm:@supabase/supabase-js@2";

const env = (name: string) => Deno.env.get(name) ?? "";
const origin = env("WEB_ORIGIN") || "https://homefriendmassage-boop.github.io";
const headers = {
  "Access-Control-Allow-Origin": origin,
  "Access-Control-Allow-Headers": "authorization, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Content-Type": "application/json",
  "Cache-Control": "no-store",
};
const reply = (code: string, status: number) => new Response(JSON.stringify({
  ok: status === 200, code,
}), { status, headers });
const extensions = new Map([
  ["image/jpeg", "jpg"], ["image/png", "png"],
  ["image/gif", "gif"], ["image/webp", "webp"],
]);

function exactAccount(value: unknown) {
  if (typeof value !== "string") return "";
  const normalized = value.replace(/[ -]/g, "");
  return /^\d{6,20}$/.test(normalized) ? normalized : "";
}

function exactPromptPay(proxy) {
  const value = typeof proxy?.account === "string" ? proxy.account.replace(/[ -]/g, "") : "";
  if (proxy?.type === "MSISDN") {
    if (/^0\d{9}$/.test(value)) return value;
    if (/^(?:\+66|0066|66)\d{9}$/.test(value)) return "0" + value.slice(-9);
  }
  if (proxy?.type === "NATID" && /^\d{13}$/.test(value)) return value;
  if (proxy?.type === "EWALLETID" && /^\d{15}$/.test(value)) return value;
  return "";
}

export function identifyWalletReceiver(slip, profile) {
  const matched = slip?.matchedAccount;
  const bank = matched?.bank?.code;
  const number = exactAccount(matched?.bankNumber);
  if (matched && typeof bank === "string" && /^\d{3}$/.test(bank) && number) return { bank, number };
  if (matched) return null;

  const raw = slip?.rawSlip?.receiver;
  const rawBank = typeof raw?.bank?.id === "string" && /^\d{3}$/.test(raw.bank.id) && raw.bank.id !== "000"
    ? raw.bank.id : "";
  const rawAccount = raw?.account?.bank?.type === "BANKAC" ? exactAccount(raw.account.bank.account) : "";
  if (rawBank && rawAccount) return { bank: rawBank, number: rawAccount };

  const promptpay = exactPromptPay(raw?.account?.proxy);
  if (promptpay && profile?.promptpay === promptpay && (!rawBank || rawBank === profile.bank_code)) {
    return { bank: profile.bank_code, number: profile.bank_number };
  }
  return null;
}

function comparableAccountName(value: unknown) {
  if (typeof value !== "string") return "";
  return value.normalize("NFKC").trim().toLowerCase()
    .replace(/^(?:นางสาว|นาย|นาง|น\.\s*ส\.\s*|(?:mr|mrs|ms|miss)\.?\s+)/u, "")
    .replace(/\s+/gu, "");
}

export function matchesWalletRecipientName(slip, profile) {
  const name = comparableAccountName(profile?.account_name);
  const raw = slip?.rawSlip?.receiver?.account?.name;
  return Boolean(name && [raw?.th, raw?.en].some(value => comparableAccountName(value) === name));
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers });
  if (req.method !== "POST") return reply("METHOD_NOT_ALLOWED", 405);
  if (req.headers.get("origin") && req.headers.get("origin") !== origin) return reply("ORIGIN_INVALID", 403);

  const shopLogin = new URL(req.url).searchParams.get("shop_login") === "1";
  const thunder = env("THUNDER_API_KEY");
  const url = env("SUPABASE_URL");
  const key = env("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !key) return reply("AUTO_CREDIT_DISABLED", 503);
  const token = req.headers.get("authorization")?.match(/^Bearer (\S+)$/i)?.[1];
  if (!token || token.length > 16000) return reply("LINE_AUTH_INVALID", 401);

  try {
    if (!req.headers.get("content-type")?.toLowerCase().startsWith("multipart/form-data")) return reply("FORM_REQUIRED", 415);
    if (Number(req.headers.get("content-length")) > 4_250_000) return reply("IMAGE_INVALID", 413);
    const input = await req.formData();
    const shop = input.get("shop_id");
    const amount = input.get("amount");
    const image = input.get("image");
    if (typeof shop !== "string" || !/^SHOP_[0-9]{3,}$/.test(shop)) return reply("SHOP_INVALID", 400);
    const db = createClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } });
    const channel = shopLogin ? shopPlayerChannel(env, shop, await readShopPlayerOverride(db, shop)) : env("LINE_CHANNEL_ID_PLAYER");
    if (!channel) return reply("LINE_AUTH_INVALID", 401);
    const identity = await fetch("https://api.line.me/oauth2/v2.1/verify", {
      method: "POST",
      body: new URLSearchParams({ id_token: token, client_id: channel }),
      signal: AbortSignal.timeout(8000),
    });
    if (!identity.ok) return reply("LINE_AUTH_INVALID", 401);
    const claims = await identity.json();
    let uid = claims.sub;
    if (typeof uid !== "string" || !/^U[0-9a-f]{32}$/i.test(uid) ||
        claims.aud !== channel || !(Number(claims.exp) * 1000 > Date.now())) return reply("LINE_AUTH_INVALID", 401);
    if (typeof amount !== "string" || !/^\d{1,9}(?:\.\d{1,2})?$/.test(amount) || Number(amount) < 100) {
      return reply("AMOUNT_INVALID", 400);
    }
    if (!(image instanceof File) || !extensions.has(image.type) || !image.size || image.size > 4_194_304) {
      return reply("IMAGE_INVALID", 400);
    }

    if (shopLogin) {
      const mapping = await db.rpc("resolve_shop_oa_member", { p_shop: shop, p_oa_uid: uid });
      if (mapping.error) return reply("WALLET_UNAVAILABLE", 503);
      if (!mapping.data) return reply("OA_ACCOUNT_NOT_LINKED", 403);
      uid = mapping.data;
    }
    const [member, application, account, store, depositProfile] = await Promise.all([
      db.from("users").select("role,member_id").eq("uid", uid).eq("shop_id", shop).eq("status", "Active").maybeSingle(),
      db.from("membership_applications").select("member_id").eq("line_uid", uid).eq("shop_id", shop).eq("state", "Approved").maybeSingle(),
      db.from("wallet_receiving_accounts").select("shop_id").eq("shop_id", shop).eq("enabled", true).lte("auto_credit_from", new Date().toISOString()).limit(1),
      db.from("shops").select("status").eq("shop_id", shop).maybeSingle(),
      db.from("shop_payment_profiles").select("manual_deposits").eq("shop_id", shop).maybeSingle(),
    ]);
    if (member.error || application.error || account.error || store.error || depositProfile.error) return reply("WALLET_UNAVAILABLE", 503);
    if (String(store.data?.status).toLowerCase() !== "active") return reply("SHOP_NOT_AVAILABLE", 403);
    if (!member.data || !application.data || member.data.member_id !== application.data.member_id ||
        member.data.role === "Backer") return reply("PLAYER_ACCESS_REQUIRED", 403);

    const digest = await crypto.subtle.digest("SHA-256", await image.arrayBuffer());
    const hash = Array.from(new Uint8Array(digest), byte => byte.toString(16).padStart(2, "0")).join("");
    if (depositProfile.data?.manual_deposits === true) {
      const path = shop + "/" + uid + "/manual-" + crypto.randomUUID() + "." + extensions.get(image.type);
      const bucket = db.storage.from("slips-private");
      const upload = await bucket.upload(path, image, { contentType: image.type, upsert: false });
      if (upload.error) return reply("STORAGE_ERROR", 500);
      const queued = await db.rpc("queue_manual_wallet_deposit", {
        p_shop: shop, p_uid: uid, p_amount: amount, p_path: path, p_hash: hash,
      });
      if (queued.error) return reply("WALLET_UNAVAILABLE", 503);
      if (queued.data !== "REVIEW_QUEUED") await bucket.remove([path]).catch(() => {});
      return reply(queued.data || "WALLET_UNAVAILABLE",
        ["REVIEW_QUEUED", "REVIEW_ALREADY_QUEUED"].includes(queued.data) ? 200 : 409);
    }
    if (!thunder || !account.data.length) return reply("AUTO_CREDIT_DISABLED", 503);

    const prior = await db.from("wallet_slip_credits").select("amount")
      .eq("shop_id", shop).eq("uid", uid).eq("image_hash", hash).maybeSingle();
    if (prior.error) return reply("WALLET_UNAVAILABLE", 503);
    if (prior.data) return Number(prior.data.amount) === Number(amount)
      ? reply("ALREADY_CREDITED", 200) : reply("AMOUNT_MISMATCH", 422);

    const form = new FormData();
    form.set("image", image);
    form.set("matchAccount", "true");
    form.set("matchAmount", amount);
    form.set("checkDuplicate", "false");
    const verify = () => fetch("https://api.thunder.in.th/v2/verify/bank", {
      method: "POST", headers: { Authorization: "Bearer " + thunder }, body: form,
      signal: AbortSignal.timeout(7000),
    });
    const retryable = (response: Response | null) => !response || [502, 503, 504].includes(response.status);
    let response = await verify().catch(() => null);
    if (retryable(response)) {
      if (response?.body) await response.body.cancel().catch(() => {});
      response = await verify().catch(() => null);
    }
    if (!response || response.status === 429 || response.status >= 500) {
      console.error("wallet slip provider unavailable", { shop, status: response?.status ?? 0 });
      return reply("SLIP_PROVIDER_UNAVAILABLE", 503);
    }
    if ([401, 403].includes(response.status)) {
      console.error("wallet slip provider authorization failed", { shop, status: response.status });
      return reply("SLIP_PROVIDER_AUTH", 503);
    }
    const payload = await response.json().catch(() => null);
    if (!response.ok || payload?.success !== true) {
      console.warn("wallet slip rejected by provider", { shop, status: response.status });
      return reply("SLIP_NOT_VERIFIED", 422);
    }

    const slip = payload.data;
    const ref = slip?.rawSlip?.transRef;
    const time = Date.parse(slip?.rawSlip?.date);
    if (slip?.isDuplicate === true) return reply("DUPLICATE_SLIP", 409);
    if (typeof ref !== "string" || !ref.trim() || ref.length > 160 ||
        !Number.isFinite(time) || time > Date.now() + 60000) return reply("SLIP_NOT_VERIFIED", 422);
    const actual = slip?.amountInSlip;
    if (typeof actual !== "number" || !/^\d{1,9}(?:\.\d{1,2})?$/.test(String(actual)) || actual <= 0) {
      return reply("SLIP_NOT_VERIFIED", 422);
    }
    if (actual < 100) return reply("WALLET_MINIMUM", 422);
    const amountMismatch = actual !== Number(amount);
    if (!amountMismatch && slip.isAmountMatched !== true) return reply("SLIP_NOT_VERIFIED", 422);

    let profile = null;
    const proxy = exactPromptPay(slip?.rawSlip?.receiver?.account?.proxy);
    if (!slip?.matchedAccount) {
      const configured = await db.from("shop_payment_profiles").select("bank_code,bank_number,account_name,promptpay")
        .eq("shop_id", shop).maybeSingle();
      if (configured.error) return reply("WALLET_UNAVAILABLE", 503);
      profile = configured.data;
    }
    const exactReceiver = identifyWalletReceiver(slip, profile);
    if (!exactReceiver && proxy && profile?.promptpay && proxy !== profile.promptpay) {
      return reply("RECEIVER_MISMATCH", 422);
    }
    const nameMatches = !exactReceiver && matchesWalletRecipientName(slip, profile);
    const receiver = exactReceiver ?? (nameMatches ? { bank: profile.bank_code, number: profile.bank_number } : null);
    if (!receiver) return reply("RECEIVER_UNCONFIRMED", 422);
    const reviewReason = !exactReceiver
      ? (amountMismatch ? "AMOUNT_AND_RECEIVER" : "RECEIVER_UNCONFIRMED")
      : (amountMismatch ? "AMOUNT_MISMATCH" : null);
    const { bank, number: normalizedNumber } = receiver;
    const match = await db.from("wallet_receiving_accounts").select("auto_credit_from")
      .eq("bank_code", bank).eq("bank_number", normalizedNumber).eq("shop_id", shop).eq("enabled", true).maybeSingle();
    if (match.error) return reply("WALLET_UNAVAILABLE", 503);
    const cutoff = Date.parse(match.data?.auto_credit_from);
    if (!Number.isFinite(cutoff) || cutoff > Date.now()) return reply("RECEIVER_MISMATCH", 422);
    if (time < cutoff) return reply("SLIP_BEFORE_ACCOUNT_ENABLED", 422);

    const id = crypto.randomUUID();
    const path = shop + "/" + uid + "/" + id + "." + extensions.get(image.type);
    const bucket = db.storage.from("slips-private");
    const upload = await bucket.upload(path, image, { contentType: image.type, upsert: false });
    if (upload.error) return reply("STORAGE_ERROR", 500);
    const reference = {
      p_id: id, p_shop: shop, p_uid: uid, p_ref: ref.trim(),
      p_bank: bank, p_number: normalizedNumber, p_path: path, p_slip_at: new Date(time).toISOString(),
    };
    const credit = reviewReason
      ? await db.rpc("queue_verified_wallet_slip", {
        ...reference, p_claimed: amount, p_actual: actual, p_reason: reviewReason,
      })
      : await db.rpc("credit_verified_wallet_slip", { ...reference, p_hash: hash, p_amount: amount });
    if (["WALLET_MANUAL_MODE_CHANGED", "DUPLICATE_SLIP"].includes(credit.error?.message)) {
      await bucket.remove([path]);
      return reply(credit.error.message, 409);
    }
    if (credit.error?.code === "P7201" || credit.error?.code === "23505") {
      await bucket.remove([path]);
      return credit.error.code === "P7201" ? reply("SLIP_QUOTA_EXHAUSTED", 409) : reply("DUPLICATE_SLIP", 409);
    }
    if (credit.error) return reply("WALLET_UNAVAILABLE", 503);
    if (credit.data === "REVIEW_QUEUED") return reply(credit.data, 200);
    if (credit.data === "CREDITED") {
      try {
        const settings = await db.from("shop_oa_runtime").select("line_oa_token,line_notifications_enabled")
          .eq("shop_id", shop).maybeSingle();
        const token = settings.data?.line_oa_token;
        if (token && settings.data?.line_notifications_enabled !== false) {
          const title = "🎉 เติมเครดิตสำเร็จ";
          const color = "#047857";
          const time = new Date().toLocaleString("th-TH", {
            dateStyle: "medium", timeStyle: "short", timeZone: "Asia/Bangkok",
          });
          const message = { type: "flex", altText: title, contents: {
            type: "bubble",
            body: { type: "box", layout: "vertical", spacing: "sm", contents: [
              { type: "text", text: title, weight: "bold", color, wrap: true },
              { type: "text", text: "สมาชิก " + formatMemberCode(shop, member.data.member_id), wrap: true },
              { type: "text", text: "ยอดที่เติม ฿" + Number(amount).toLocaleString("th-TH", { maximumFractionDigits: 2 }), size: "xl", weight: "bold", color, wrap: true },
              { type: "text", text: "เลขอ้างอิงรายการ " + id, wrap: true },
              { type: "text", text: "วันที่และเวลา " + time + " น. (เวลาไทย)", wrap: true },
            ] },
          } };
          const recipient = await db.rpc("resolve_shop_oa_recipient", { p_shop: shop, p_member: uid });
          if (recipient.error || !recipient.data) return reply("CREDITED", 200);
          const flex = {
            ...message, contents: { ...message.contents, footer: { type: "box", layout: "vertical", contents: [{
              type: "button", style: "primary", color, action: {
                type: "uri", label: "เข้าหน้าใช้งาน", uri: shopPlayerUrl(env, shop, await readShopPlayerOverride(db, shop)),
              },
            }] } },
          };
          const sent = await fetch("https://api.line.me/v2/bot/message/push", {
            method: "POST", headers: { Authorization: "Bearer " + token, "Content-Type": "application/json" },
            body: JSON.stringify({ to: recipient.data, messages: [flex] }), signal: AbortSignal.timeout(3000),
          });
          if (!sent.ok) console.error("wallet automatic credit LINE notification rejected", sent.status);
        }
      } catch { console.error("wallet automatic credit LINE notification unavailable"); }
      return reply("CREDITED", 200);
    }
    await bucket.remove([path]);
    if (["ALREADY_CREDITED", "REVIEW_ALREADY_QUEUED"].includes(credit.data)) return reply(credit.data, 200);
    return reply(credit.data, credit.data === "DUPLICATE_SLIP" ? 409 : 422);
  } catch {
    return reply("WALLET_UNAVAILABLE", 503);
  }
});

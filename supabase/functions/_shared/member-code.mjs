export function formatMemberCode(shopId, memberId) {
  const shop = /^SHOP_?([0-9]{3,})$/.exec(String(shopId ?? ''));
  if (!shop || !/^M[0-9]{4,}$/.test(String(memberId ?? ''))) return memberId;
  const shopNumber = shop[1].replace(/^0+(?=[0-9])/, '').padStart(3, '0');
  return 'SHOP' + shopNumber + '-' + memberId;
}

export function parseMemberCode(shopId, input) {
  const value = String(input ?? '').trim().toUpperCase();
  if (/^M[0-9]{4,}$/.test(value)) return value;
  const code = /^(?:SHOP[0-9]{3,}-M|M[0-9]*-)([0-9]{4,})$/.exec(value);
  if (!code) return null;
  const canonical = 'M' + code[1];
  if (formatMemberCode(shopId, canonical) === value) return canonical;
  const shop = /^SHOP_([0-9]{3,})$/.exec(String(shopId ?? ''));
  const legacy = shop && 'M' + (shop[1] === '000' ? '' : shop[1]) + '-' + code[1];
  return legacy === value ? canonical : null;
}

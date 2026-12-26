// Shared helpers for both pages.
const TIMES = ['3:45','4:30','5:15','6:00','6:45','7:30','8:15','9:00'];
const DN = {6:'السبت',1:'الاتنين',3:'الأربع'};
const MN = ['يناير','فبراير','مارس','أبريل','مايو','يونيو','يوليو','أغسطس','سبتمبر','أكتوبر','نوفمبر','ديسمبر'];
const $ = i => document.getElementById(i);
const esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const wa = (to, m) => 'https://wa.me/' + String(to).replace(/\D/g, '') + '?text=' + encodeURIComponent(m);
const egp = n => Number(n || 0).toLocaleString('en-US') + ' جنيه';
// 'YYYY-MM-DD' -> local Date (no UTC shift)
const pd = s => { const [y, m, d] = s.split('-').map(Number); return new Date(y, m - 1, d); };
const ds = t => t.getFullYear() + '-' + String(t.getMonth() + 1).padStart(2, '0') + '-' + String(t.getDate()).padStart(2, '0');
const lbl = s => { const t = typeof s === 'string' ? pd(s) : s; return DN[t.getDay()] + ' ' + t.getDate() + ' ' + MN[t.getMonth()]; };
const db = (window.SSS?.url && window.supabase) ? window.supabase.createClient(SSS.url, SSS.key) : null;

let onAct = null;
function sheet(html, cb) { $('db').innerHTML = html; onAct = cb || null; $('dl').showModal(); }
document.addEventListener('DOMContentLoaded', () => {
  const d = $('dl'); if (!d) return;
  d.addEventListener('click', async e => {
    if (e.target === d || e.target.closest('[data-x]')) return d.close();
    const a = e.target.closest('[data-a]');
    if (a && onAct) { a.disabled = true; try { await onAct(a.dataset.a); d.close(); } catch (err) { a.disabled = false; alertBox(err); } }
  });
});
function alertBox(err) {
  console.error(err);
  let p = $('db').querySelector('.err');
  if (!p) { p = document.createElement('p'); p.className = 'due err'; $('db').appendChild(p); }
  p.textContent = /[\u0600-\u06FF]/.test(err?.message || '') ? err.message : 'حصلت مشكلة، جرب تاني';
}
const BACK = '<button class="b b2" data-x>رجوع</button>';

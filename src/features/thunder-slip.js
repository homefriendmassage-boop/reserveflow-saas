export async function verifyThunderSlip(client, body) {
  const { data, error } = await client.functions.invoke('thunder-verify-slip',{body});
  if (!error && typeof data?.state === 'string') return data;
  switch (error?.context?.status) {
    case 401: return {state:body.phone ? 'verification_unavailable' : 'verification_sign_in'};
    case 403: return {state:'verification_forbidden'};
    case 404: return {state:'verification_not_deployed'};
    case 429: return {state:'thunder_limit'};
    default: return {state:'verification_unavailable'};
  }
}

export function checkThunderSlip(client, bookingId, phone) {
  return verifyThunderSlip(client,{booking_id:bookingId,...(phone ? {phone} : {})});
}

export function thunderStatus(result) {
  const amount = Number(result?.amount);
  const amountText = Number.isFinite(amount) && amount > 0
    ? ' · ยอดในสลิป ' + new Intl.NumberFormat('th-TH', { style: 'currency', currency: 'THB' }).format(amount)
    : '';
  const messages = {
    verification_sign_in: 'เซสชันหลังบ้านหมดอายุ · เข้าสู่ระบบอีกครั้งก่อนตรวจสลิป',
    verification_forbidden: 'บัญชีนี้ไม่มีสิทธิ์ตรวจสลิปรายการนี้',
    verification_not_deployed: 'ระบบยังไม่พบฟังก์ชันตรวจสลิป · ติดต่อผู้ดูแล',
    verification_unavailable: 'ติดต่อระบบตรวจสลิปไม่สำเร็จ · กรุณาลองใหม่',
    confirmed: 'ตรวจผ่านและยืนยันการจองแล้ว',
    amount_review: 'ระบบพบรายการโอน แต่ยอดไม่ตรง · รอแอดมินยืนยัน',
    receiver_review: 'สลิปไม่ผ่าน · ยืนยันชื่อผู้รับ เลขบัญชี หรือเวลาโอนไม่ได้',
    duplicate_review: 'เลขอ้างอิงนี้ผูกกับรายการจองอื่นแล้ว · รอแอดมินตรวจ',
    booking_review: 'ตรวจพบรายการโอน · รอแอดมินตรวจสถานะจอง',
    qr_unreadable: 'ระบบอ่าน QR ไม่ได้ · รอแอดมินตรวจรูปสลิป',
    not_verified: 'ระบบยังยืนยันรายการนี้ไม่ได้ · รอแอดมินตรวจ',
    thunder_limit: 'ระบบตรวจสลิปอัตโนมัติจำกัดการตรวจในขณะนี้ · กรุณาลองใหม่',
    thunder_access: 'ระบบตรวจสลิปอัตโนมัติปฏิเสธสิทธิ์ · ติดต่อผู้ดูแล',
    manual_review: 'ส่งสลิปแล้ว · รอแอดมินยืนยันรับชำระ',
    manual_confirmed: 'แอดมินยืนยันรับชำระด้วยตนเองแล้ว',
    no_credit: 'เครดิตตรวจสลิปหมด · รอร้านตรวจด้วยตนเอง',
    checking: 'ระบบกำลังตรวจสลิป',
    retry: 'ยังไม่มีผลยืนยันจากระบบตรวจสลิป · กดตรวจสลิปอีกครั้ง',
    provider_timeout: 'ระบบตรวจสลิปตอบกลับช้าเกินกำหนด · กรุณาลองตรวจใหม่',
    provider_unavailable: 'ระบบตรวจสลิปยังติดต่อไม่ได้ · กรุณาลองตรวจใหม่',
    provider_reference_unavailable: 'ผลตรวจจากผู้ให้บริการไม่มีเลขอ้างอิงรายการโอน จึงยังยืนยันไม่ได้',
    provider_amount_unavailable: 'ผลตรวจจากผู้ให้บริการไม่มียอดเงินในรูปแบบที่ตรวจสอบได้',
    provider_response_incomplete: 'ระบบตรวจสลิปส่งข้อมูลยอดหรือเลขอ้างอิงมาไม่ครบ · กรุณาลองตรวจใหม่',
    verification_save_unavailable: 'ระบบบันทึกผลตรวจสลิปไม่ได้ · ให้ผู้ดูแลดู Logs ของตัวตรวจสลิป',
    receiver_account_unavailable: 'ระบบตรวจสลิปไม่ได้รับเลขบัญชีผู้รับแบบเต็ม จึงยืนยันรายการไม่ได้',
    bank_account_missing: 'ร้านยังไม่ได้ตั้งบัญชีรับเงินสำหรับตรวจสลิป',
    receiver_account_mismatch: 'เลขบัญชีผู้รับจากผลตรวจไม่ตรงกับบัญชีรับเงินของร้าน',
    receiver_name_mismatch: 'ชื่อผู้รับจากผลตรวจไม่ตรงกับชื่อบัญชีที่ร้านตั้งไว้',
    payment_time_unavailable: 'ผลตรวจไม่มีเวลาโอนที่ยืนยันได้',
    payment_before_quote: 'เวลาชำระมาก่อนเวลาสร้างยอดชำระของรายการนี้',
    payment_time_future: 'เวลาโอนในผลตรวจอยู่หลังเวลาปัจจุบัน',
    receiver_name_unavailable: 'ระบบตรวจสลิปไม่ได้รับชื่อผู้รับ จึงยืนยันรายการไม่ได้',
    unavailable: 'เปิดข้อมูลตรวจสลิปไม่ได้ · กรุณาลองใหม่หรือติดต่อผู้ดูแล',
    not_configured: 'ระบบตรวจสลิปอัตโนมัติยังไม่พร้อม · รอแอดมินตรวจ'
  };
  return (messages[result?.reason] || messages[result?.state] || 'ส่งสลิปแล้ว · รอแอดมินตรวจ') + amountText;
}

export function addThunderCheck(container, client, bookingId, initial, refresh) {
  const button = document.createElement('button');
  button.type = 'button';
  button.className = 'btn soft small';
  button.textContent = 'ตรวจสลิป';
  const feedback = document.createElement('p');
  feedback.setAttribute('role', 'status');
  feedback.textContent = thunderStatus({ state: initial.verification_state, reason:initial.receiver_review_reason, amount: initial.verified_amount });
  container.append(button, feedback);

  button.addEventListener('click', async () => {
    button.disabled = true;
    feedback.textContent = 'กำลังตรวจสลิป…';
    try {
      const result = await checkThunderSlip(client, bookingId);
      feedback.textContent = thunderStatus(result);
      if (result?.reason === 'receiver_name_mismatch' && Array.isArray(result.receiver_names) && result.receiver_names.length) {
        feedback.append(document.createElement('br'), 'ชื่อผู้รับที่ระบบได้จากผลตรวจ ' +
          result.receiver_names.map(name => '“' + name + '”').join(' / '));
      }
      if (['confirmed','amount_review'].includes(result?.state) && initial.verification_state !== result.state) await refresh();
    } catch {
      feedback.textContent = thunderStatus({state:'verification_unavailable'});
    } finally {
      button.disabled = false;
    }
  });
}

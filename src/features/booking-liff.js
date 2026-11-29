export async function initBookingLiff(liffId, throughLiff) {
  try {
    if (!liffId) return null;
    if (!window.liff) {
      await new Promise((resolve,reject) => {
        const script = document.createElement('script');
        script.src = 'https://static.line-scdn.net/liff/edge/2/sdk.js';
        const timeout = setTimeout(reject,8000);
        script.onload = () => { clearTimeout(timeout); resolve(); };
        script.onerror = () => { clearTimeout(timeout); reject(); };
        document.head.append(script);
      });
    }
    await window.liff.init({liffId,withLoginOnExternalBrowser:throughLiff});
    return window.liff;
  } catch {
    return null;
  }
}

export async function submitLiffPayment(client,liff,payment) {
  const idToken = liff?.getIDToken();
  const accessToken = liff?.getAccessToken();
  if (!idToken || !accessToken) throw new Error('BOOKING_LINE_EXPIRED');
  const {data,error} = await client.functions.invoke('booking-line-payment',{
    body:{id_token:idToken,access_token:accessToken,payment}
  });
  if (error) throw new Error('BOOKING_LINE_UNAVAILABLE');
  if (data?.error) throw new Error(data.error);
  if (!data?.booking) throw new Error('BOOKING_LINE_UNAVAILABLE');
  return data.booking;
}

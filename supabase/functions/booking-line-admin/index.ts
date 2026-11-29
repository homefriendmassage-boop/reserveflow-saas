import { createClient } from 'npm:@supabase/supabase-js@2.98.0';

const cors = {
  'Access-Control-Allow-Origin': Deno.env.get('BOOKING_SITE_ORIGIN') ?? 'https://homefriendmassage-boop.github.io',
  'Access-Control-Allow-Headers': 'authorization, apikey, content-type, x-client-info',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
  'Cache-Control': 'no-store',
};
const reply = (shop: string | null, status = 200) => Response.json({ shop }, { status, headers: cors });
const client = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
  auth: { persistSession: false, autoRefreshToken: false },
});

Deno.serve(async request => {
  if (request.method === 'OPTIONS') return new Response(null, { headers: cors });
  if (request.method !== 'POST') return reply(null, 405);
  try {
    const { id_token, shop_slug } = await request.json();
    if (typeof id_token !== 'string' || !id_token || id_token.length > 4096 ||
      typeof shop_slug !== 'string' || !/^[a-z0-9-]{1,100}$/.test(shop_slug)) return reply(null, 400);

    const { data: liffId, error: configError } = await client.rpc('shop_booking_liff', { p_shop_slug: shop_slug });
    if (configError) return reply(null, 503);
    if (typeof liffId !== 'string') return reply(null);

    const channelId = liffId.split('-')[0];
    const verification = await fetch('https://api.line.me/oauth2/v2.1/verify', {
      method: 'POST',
      body: new URLSearchParams({ id_token, client_id: channelId }),
      signal: AbortSignal.timeout(8000), redirect: 'error',
    });
    if (!verification.ok) return reply(null);
    const { iss, aud, sub } = await verification.json();
    if (iss !== 'https://access.line.me' || aud !== channelId ||
      typeof sub !== 'string' || !/^U[0-9a-f]{32}$/.test(sub)) return reply(null);

    const { data, error } = await client.rpc('lookup_verified_line_booking_admin_shop', {
      p_line_user: sub, p_shop_slug: shop_slug,
    });
    if (error) return reply(null, 503);
    return reply(typeof data === 'string' ? data : null);
  } catch {
    return reply(null, 503);
  }
});

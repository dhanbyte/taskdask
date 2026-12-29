import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function response(body: Record<string, unknown>, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

function getAdminApiKey() {
  try {
    const keys = JSON.parse(Deno.env.get("SUPABASE_SECRET_KEYS") || "{}") as Record<string, unknown>;
    const key = keys.default ?? keys.parceldesk_edge;
    return typeof key === "string" ? key : "";
  } catch {
    return "";
  }
}

Deno.serve(async (request) => {
  if (request.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (request.method !== "POST") return response({ error: "Method not allowed." }, 405);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const secretKey = getAdminApiKey();
  const publishableKey = request.headers.get("apikey");
  if (!supabaseUrl || !secretKey || !publishableKey) {
    return response({ error: "Client ID sign-in is not configured." }, 500);
  }

  const body = await request.json().catch(() => null);
  const clientId = typeof body?.clientId === "string" ? body.clientId.trim() : "";
  const password = typeof body?.password === "string" ? body.password : "";
  if (!clientId || !password) {
    return response({ error: "Client ID or password does not match an active account." }, 401);
  }

  const adminClient = createClient(supabaseUrl, secretKey, {
    auth: { autoRefreshToken: false, persistSession: false },
  });
  const { data: client, error: clientError } = await adminClient
    .from("clients")
    .select("id, login_email, auth_uid, active")
    .eq("id", clientId)
    .maybeSingle();
  if (clientError) return response({ error: "Client ID sign-in is temporarily unavailable." }, 500);
  if (!client || client.active !== true || !client.login_email || !client.auth_uid) {
    return response({ error: "Client ID or password does not match an active account." }, 401);
  }

  const { data: profile, error: profileError } = await adminClient
    .from("profiles")
    .select("role, active, client_id")
    .eq("id", client.auth_uid)
    .maybeSingle();
  if (profileError) return response({ error: "Client ID sign-in is temporarily unavailable." }, 500);
  if (profile?.role !== "client" || profile.active !== true || profile.client_id !== client.id) {
    return response({ error: "Client ID or password does not match an active account." }, 401);
  }

  const authClient = createClient(supabaseUrl, publishableKey, {
    auth: { autoRefreshToken: false, persistSession: false },
  });
  const { data: authData, error: authError } = await authClient.auth.signInWithPassword({
    email: client.login_email.trim().toLowerCase(),
    password,
  });
  if (authError || !authData.user || authData.user.id !== client.auth_uid || !authData.session) {
    return response({ error: "Client ID or password does not match an active account." }, 401);
  }

  return response({
    access_token: authData.session.access_token,
    refresh_token: authData.session.refresh_token,
  });
});

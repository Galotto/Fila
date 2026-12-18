// ====== EDITE SÓ ESTAS DUAS LINHAS ======
const SUPABASE_URL = "https://kvunejoaimjuxepbfteb.supabase.co";
const SUPABASE_KEY = "sb_publishable_Vgwl2qbsV_AiZkpiSpb7tA_nj58UWwN";
// ========================================

// Sessão do atendente: fica só nesta aba (sessionStorage).
const SESSAO_ATENDENTE = "fila_atendente";
// Sessão anônima do cliente: fica neste navegador (localStorage).
const SESSAO_CLIENTE = "fila_cliente";

function lerSessao(chave, store) {
  try { return JSON.parse(store.getItem(chave) || "null"); } catch (e) { return null; }
}

async function authPost(caminho, corpo) {
  const r = await fetch(`${SUPABASE_URL}/auth/v1/${caminho}`, {
    method: "POST",
    headers: { apikey: SUPABASE_KEY, "Content-Type": "application/json" },
    body: JSON.stringify(corpo || {}),
  });
  const d = await r.json().catch(() => ({}));
  if (!r.ok) {
    if (d.code === "anonymous_provider_disabled" || d.error_code === "anonymous_provider_disabled")
      throw new Error("Login de cliente desativado no Supabase. Ligue 'Allow anonymous sign-ins' em Authentication > Sign In / Providers.");
    throw new Error(d.msg || d.error_description || d.message || d.error || "Erro de autenticação");
  }
  return d;
}

function novaSessao(d, antiga) {
  return {
    access_token: d.access_token,
    refresh_token: d.refresh_token || (antiga && antiga.refresh_token),
    expira_em: Date.now() + (d.expires_in || 3600) * 1000,
    user: d.user || (antiga && antiga.user),
  };
}

async function login(email, senha) {
  const d = await authPost("token?grant_type=password", { email, password: senha });
  sessionStorage.setItem(SESSAO_ATENDENTE, JSON.stringify(novaSessao(d)));
  return d.user;
}
function sessaoAtendente() { return lerSessao(SESSAO_ATENDENTE, sessionStorage); }
function sairAtendente() { sessionStorage.removeItem(SESSAO_ATENDENTE); }

// Cria (uma vez) um usuário anônimo para o cliente. Precisa de
// "Allow anonymous sign-ins" ligado no Supabase.
async function sessaoCliente() {
  const s = lerSessao(SESSAO_CLIENTE, localStorage);
  if (s && s.user && s.user.is_anonymous) return s;
  const d = await authPost("signup", {});
  const nova = novaSessao(d);
  localStorage.setItem(SESSAO_CLIENTE, JSON.stringify(nova));
  return nova;
}
function usuarioCliente() {
  const s = lerSessao(SESSAO_CLIENTE, localStorage);
  return s && s.user ? s.user.id : null;
}

async function tokenDe(chave, store) {
  const s = lerSessao(chave, store);
  if (!s) return null;
  if (s.expira_em && Date.now() < s.expira_em - 60000) return s.access_token;
  try {
    const d = await authPost("token?grant_type=refresh_token", { refresh_token: s.refresh_token });
    const nova = novaSessao(d, s);
    store.setItem(chave, JSON.stringify(nova));
    return nova.access_token;
  } catch (e) {
    store.removeItem(chave);
    return null;
  }
}

async function requisitar(path, opts, chave, store, clienteAnonimo) {
  if (clienteAnonimo) await sessaoCliente();
  const token = await tokenDe(chave, store);
  if (!token) {
    const e = new Error("Sessão expirada. Entre novamente.");
    e.status = 401;
    throw e;
  }
  const r = await fetch(SUPABASE_URL + "/rest/v1/" + path, {
    ...opts,
    headers: {
      apikey: SUPABASE_KEY,
      "Content-Type": "application/json",
      Prefer: "return=representation",
      Authorization: "Bearer " + token,
      ...(opts.headers || {}),
    },
  });
  if (!r.ok) {
    const e = new Error(await r.text());
    e.status = r.status;
    throw e;
  }
  return r.status === 204 ? null : r.json();
}

// Atendente: usa o login com e-mail e senha (api/rpc)
const api = (path, opts = {}) => requisitar(path, opts, SESSAO_ATENDENTE, sessionStorage, false);
// Cliente: usa a sessão anônima criada sozinha (api/rpc)
const apiCliente = (path, opts = {}) => requisitar(path, opts, SESSAO_CLIENTE, localStorage, true);

const esc = s => String(s ?? "").replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));

function dur(ms) {
  ms = Math.max(0, ms);
  const s = Math.floor(ms / 1000), h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), x = s % 60;
  const p = n => String(n).padStart(2, "0");
  return h ? `${h}:${p(m)}:${p(x)}` : `${m}:${p(x)}`;
}

// ============================================================
// ASSISTENTE DE KITS (21/12/2026) — ponte entre o app e a OpenAI.
//
// O app manda {"mensagens": [...], "ferramentas": [...]} no formato de
// chat da OpenAI e recebe {"mensagem": {...}} — a resposta do modelo,
// com texto e/ou pedidos de ferramenta. Quem EXECUTA as ferramentas
// (buscar produto, calcular margem, salvar proposta) é o app, com o
// login do gestor e o mesmo código de cálculo do resto do app
// (lib/agenteKits.ts). Esta função não lê nem grava nada do negócio.
//
// Por que existe: a chave da OpenAI fica só aqui, nos segredos da
// função; o app nunca a vê. E só gestor usa (decisão do usuário,
// 21/12/2026) — conferido abaixo pelo perfil de quem chamou.
//
// Segredos (Edge Functions > Secrets):
//   OPENAI_API_KEY  chave da OpenAI
//   OPENAI_MODEL    opcional; padrão gpt-6.1-terra (o gpt-5-mini foi
//                   desligado pela OpenAI em 11/12/2026)
//   OPENAI_REASONING_EFFORT  opcional; padrão none. No /v1/chat/completions
//                   o gpt-6.1-terra só aceita ferramentas com raciocínio
//                   "none" — sem mandar, ele usa o padrão dele e recusa.
//                   Para um modelo sem raciocínio (que rejeita o campo),
//                   ponha "omitir".
// SUPABASE_URL e SUPABASE_ANON_KEY o Supabase já fornece.
// ============================================================
import { createClient } from 'jsr:@supabase/supabase-js@2';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const MODELO_PADRAO = 'gpt-6.1-terra';
// Limites pra não virar um proxy aberto nem uma conta gigante por engano.
const MAX_MENSAGENS = 120;
const MAX_FERRAMENTAS = 20;
const MAX_BYTES = 400_000;
const TEMPO_LIMITE_MS = 120_000;

function responder(corpo: unknown, status = 200): Response {
  return new Response(JSON.stringify(corpo), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return responder({ erro: 'Use POST.' }, 405);

  const chave = Deno.env.get('OPENAI_API_KEY');
  if (!chave) return responder({ erro: 'Falta o segredo OPENAI_API_KEY da função agente-kits.' }, 500);
  const modelo = Deno.env.get('OPENAI_MODEL') || MODELO_PADRAO;
  const esforco = (Deno.env.get('OPENAI_REASONING_EFFORT') || 'none').trim();

  const autorizacao = req.headers.get('Authorization');
  if (!autorizacao) return responder({ erro: 'Sem login.' }, 401);

  const supabase = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_ANON_KEY')!, {
    global: { headers: { Authorization: autorizacao } },
    auth: { persistSession: false },
  });
  const { data: usuario, error: erroUsuario } = await supabase.auth.getUser(autorizacao.replace(/^Bearer\s+/i, ''));
  if (erroUsuario || !usuario?.user) return responder({ erro: 'Login inválido ou expirado. Entre de novo.' }, 401);
  const { data: perfil } = await supabase.from('profiles').select('role').eq('id', usuario.user.id).maybeSingle();
  if (perfil?.role !== 'gestor') return responder({ erro: 'O assistente de kits é só para gestor.' }, 403);

  const texto = await req.text();
  if (texto.length > MAX_BYTES) return responder({ erro: 'Conversa longa demais. Comece uma nova conversa.' }, 413);
  let mensagens: unknown[];
  let ferramentas: unknown[];
  try {
    const corpo = JSON.parse(texto);
    mensagens = Array.isArray(corpo?.mensagens) ? corpo.mensagens : [];
    ferramentas = Array.isArray(corpo?.ferramentas) ? corpo.ferramentas : [];
  } catch {
    return responder({ erro: 'Pedido inválido.' }, 400);
  }
  if (mensagens.length === 0) return responder({ erro: 'Sem mensagens.' }, 400);
  if (mensagens.length > MAX_MENSAGENS) return responder({ erro: 'Conversa longa demais. Comece uma nova conversa.' }, 413);
  if (ferramentas.length > MAX_FERRAMENTAS) return responder({ erro: 'Ferramentas demais.' }, 400);

  let resposta: Response;
  try {
    resposta = await fetch('https://api.openai.com/v1/chat/completions', {
      method: 'POST',
      headers: { Authorization: `Bearer ${chave}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({
        model: modelo,
        messages: mensagens,
        ...(esforco && esforco !== 'omitir' ? { reasoning_effort: esforco } : {}),
        ...(ferramentas.length > 0 ? { tools: ferramentas, tool_choice: 'auto' } : {}),
      }),
      signal: AbortSignal.timeout(TEMPO_LIMITE_MS),
    });
  } catch {
    return responder({ erro: 'A OpenAI demorou demais para responder. Tente de novo.' }, 504);
  }

  const dados = await resposta.json().catch(() => null);
  if (!resposta.ok) {
    const motivo = dados?.error?.message ?? `HTTP ${resposta.status}`;
    return responder({ erro: `OpenAI recusou: ${motivo}` }, 502);
  }
  const mensagem = dados?.choices?.[0]?.message;
  if (!mensagem) return responder({ erro: 'A OpenAI não devolveu resposta.' }, 502);

  return responder({
    mensagem: {
      role: 'assistant',
      content: mensagem.content ?? null,
      ...(Array.isArray(mensagem.tool_calls) && mensagem.tool_calls.length > 0 ? { tool_calls: mensagem.tool_calls } : {}),
    },
    uso: dados?.usage ?? null,
  });
});

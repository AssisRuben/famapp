// ============================================================
// CHAT WHATSAPP — foto do perfil dos clientes (05/12/2026).
//
// O app pede {"ids": [12, 13, ...]} (ids de chat_conversas) e recebe
// {"fotos": {"12": "https://pps.whatsapp.net/...", "13": null}}.
//   link  = foto do WhatsApp (o link vence em alguns dias; o app guarda 24 h)
//   null  = sem foto ou foto escondida
//   fora da resposta = não deu para consultar agora (o app tenta mais tarde)
// "motivos" (15/12/2026): para quem ficou sem foto, o que a Evolution
// respondeu em cada tentativa (o app ignora; serve para olhar no F12).
//
// Tenta o telefone (jid) e, sem foto, o id interno do WhatsApp (lid): no
// WhatsApp novo parte dos contatos só responde pelo lid (15/12/2026).
//
// Nada é gravado no banco (decisão do usuário, 05/12/2026: "como o Gmail").
// A chave da Evolution fica só aqui, nos segredos da função; o app nunca
// a vê. A consulta às conversas usa o login de quem pediu, então a RLS
// decide o que cada um pode ver.
//
// Segredos (Edge Functions > Secrets):
//   EVOLUTION_URL  https://evolution.gestaopec.com.br
//   EVOLUTION_KEY  a mesma apikey da credencial da Evolution no n8n
// SUPABASE_URL e SUPABASE_ANON_KEY o Supabase já fornece.
// ============================================================
import { createClient } from 'jsr:@supabase/supabase-js@2';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
// por pedido; o app manda em lotes menores
const MAX_IDS = 30;
// consultas ao WhatsApp ao mesmo tempo: devagar de propósito
const SIMULTANEAS = 3;
const TEMPO_LIMITE_MS = 8000;

function responder(corpo: unknown, status = 200): Response {
  return new Response(JSON.stringify(corpo), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
}

interface Tentativa {
  // undefined = falhou (tentar mais tarde); null = não tem foto
  foto: string | null | undefined;
  motivo: string;
}

async function buscarFoto(url: string, chave: string, instancia: string, numero: string): Promise<Tentativa> {
  const rotulo = numero.replace(/^(\d{4})\d+(\d{4}@)/, '$1…$2');
  try {
    const resposta = await fetch(`${url}/chat/fetchProfilePictureUrl/${encodeURIComponent(instancia)}`, {
      method: 'POST',
      headers: { apikey: chave, 'Content-Type': 'application/json' },
      body: JSON.stringify({ number: numero }),
      signal: AbortSignal.timeout(TEMPO_LIMITE_MS),
    });
    const texto = await resposta.text();
    const motivo = `${rotulo} HTTP ${resposta.status}: ${texto.slice(0, 200)}`;
    // 4xx: número que o WhatsApp não reconhece; tratar como sem foto
    if (resposta.status >= 400 && resposta.status < 500 && resposta.status !== 401 && resposta.status !== 429) {
      return { foto: null, motivo };
    }
    if (!resposta.ok) return { foto: undefined, motivo };
    let dados: any = null;
    try {
      dados = JSON.parse(texto);
    } catch {
      // segue: sem foto
    }
    const foto = dados?.profilePictureUrl ?? dados?.data?.profilePictureUrl ?? dados?.profilePicUrl;
    return { foto: typeof foto === 'string' && foto.startsWith('https://') ? foto : null, motivo };
  } catch (e) {
    return { foto: undefined, motivo: `${rotulo} ${e instanceof Error ? e.message : 'falhou'}` };
  }
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return responder({ erro: 'Use POST.' }, 405);

  const evolutionUrl = Deno.env.get('EVOLUTION_URL')?.replace(/\/+$/, '');
  const evolutionKey = Deno.env.get('EVOLUTION_KEY');
  if (!evolutionUrl || !evolutionKey) {
    return responder({ erro: 'Faltam os segredos EVOLUTION_URL e EVOLUTION_KEY da função chat-foto.' }, 500);
  }
  const autorizacao = req.headers.get('Authorization');
  if (!autorizacao) return responder({ erro: 'Sem login.' }, 401);

  let ids: number[];
  try {
    const corpo = await req.json();
    const brutos: unknown[] = Array.isArray(corpo?.ids) ? corpo.ids : [];
    ids = [...new Set(brutos.map(Number).filter((n) => Number.isInteger(n) && n > 0))].slice(0, MAX_IDS);
  } catch {
    return responder({ erro: 'Pedido inválido.' }, 400);
  }
  if (ids.length === 0) return responder({ fotos: {} });

  const supabase = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_ANON_KEY')!, {
    global: { headers: { Authorization: autorizacao } },
    auth: { persistSession: false },
  });
  const [conversas, config] = await Promise.all([
    supabase.from('chat_conversas').select('id, jid, lid').in('id', ids),
    supabase.from('chat_config').select('instancia').eq('id', 1).maybeSingle(),
  ]);
  const erro = conversas.error ?? config.error;
  if (erro) return responder({ erro: erro.message }, 403);
  const instancia: string | null = config.data?.instancia ?? null;
  if (!instancia) return responder({ fotos: {} });

  // primeiro o mesmo número que o envio usa (chat_reivindicar_envios)
  const fila = (conversas.data ?? []).map((c) => ({
    id: String(c.id),
    numeros: [c.jid, c.lid].filter((n): n is string => typeof n === 'string' && n.length > 0),
  }));
  const fotos: Record<string, string | null> = {};
  const motivos: Record<string, string[]> = {};
  await Promise.all(
    Array.from({ length: SIMULTANEAS }, async () => {
      for (let c = fila.shift(); c; c = fila.shift()) {
        let resultado: string | null | undefined = null;
        const vistos: string[] = [];
        for (const numero of c.numeros) {
          const t = await buscarFoto(evolutionUrl, evolutionKey, instancia, numero);
          vistos.push(t.motivo);
          // erro numa tentativa e "sem foto" na outra: tenta de novo mais tarde
          if (t.foto === undefined) resultado = undefined;
          else if (t.foto) {
            resultado = t.foto;
            break;
          }
        }
        if (resultado !== undefined) fotos[c.id] = resultado;
        if (!resultado) motivos[c.id] = vistos;
      }
    })
  );
  return responder({ fotos, motivos });
});

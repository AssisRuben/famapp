import { useSyncExternalStore } from 'react';
import { repository } from '../data';
import { EnviarMidiaChatInput, MensagemChat } from '../types/domain';
import { semearUrlLocal } from './midiaChat';

// Fila local de voz/foto/PDF: o balão aparece na hora, com o arquivo
// local, e some quando a mensagem de verdade chega do banco. Vive fora da
// tela pra não perder uma gravação ao trocar de conversa.

export interface EnvioLocal {
  conversaId: string;
  // caminho final no Storage; igual no balão local e na mensagem do banco
  path: string | null;
  mensagem: MensagemChat;
  input: EnviarMidiaChatInput;
}

let envios: EnvioLocal[] = [];
const ouvintes = new Set<() => void>();

function mudar(novos: EnvioLocal[]): void {
  envios = novos;
  ouvintes.forEach((o) => o());
}

function alterar(id: string, mudanca: (e: EnvioLocal) => EnvioLocal): void {
  mudar(envios.map((e) => (e.mensagem.id === id ? mudanca(e) : e)));
}

export function ehEnvioLocal(mensagemId: string): boolean {
  return mensagemId.startsWith('local-');
}

// Chave da lista: a mesma antes e depois de o envio entrar no banco.
export function chaveMensagem(m: MensagemChat): string {
  return m.direcao === 'enviada' && m.midiaPath?.startsWith('enviadas/') ? m.midiaPath : m.id;
}

async function executar(id: string): Promise<void> {
  const envio = envios.find((e) => e.mensagem.id === id);
  if (!envio) return;
  alterar(id, (e) => ({ ...e, mensagem: { ...e.mensagem, status: 'enviando', erro: null } }));
  try {
    // Mesmo caminho nas novas tentativas: o banco reconhece e não manda
    // em dobro se a primeira já tinha entrado.
    const path = envio.path ?? (await repository.novoCaminhoMidiaChat(envio.input.extensao));
    semearUrlLocal(path, envio.input.uri);
    // caminho final já no balão local: mesma chave da mensagem do banco
    // (chaveMensagem), então o balão não é remontado quando ela chega
    alterar(id, (e) => ({ ...e, path, mensagem: { ...e.mensagem, midiaPath: path } }));
    await repository.enviarMidiaChat(envio.conversaId, path, envio.input);
    alterar(id, (e) => ({ ...e, mensagem: { ...e.mensagem, status: 'pendente' } }));
  } catch (erro) {
    const texto = erro instanceof Error ? erro.message : 'Não foi possível enviar.';
    alterar(id, (e) => ({ ...e, mensagem: { ...e.mensagem, status: 'falhou', erro: texto } }));
  }
}

export function enviarMidia(conversaId: string, input: EnviarMidiaChatInput): void {
  const id = `local-${Date.now()}-${Math.round(Math.random() * 1e6)}`;
  const tipo = input.mime.startsWith('audio/') ? 'audio' : input.mime.startsWith('image/') ? 'imagem' : 'documento';
  semearUrlLocal(id, input.uri);
  mudar([
    ...envios,
    {
      conversaId,
      path: null,
      input,
      mensagem: {
        id,
        direcao: 'enviada',
        tipo,
        texto: input.texto || null,
        status: 'enviando',
        erro: null,
        nomeAutor: null,
        criadoEm: new Date().toISOString(),
        midiaPath: id,
        midiaSegundos: input.segundos ?? null,
        midiaStatus: 'pronta',
        midiaNome: input.nome ?? null,
      },
    },
  ]);
  executar(id);
}

export function tentarEnvioDeNovo(id: string): void {
  const envio = envios.find((e) => e.mensagem.id === id);
  if (envio?.mensagem.status === 'falhou') executar(id);
}

export function removerEnvios(ids: string[]): void {
  if (ids.length === 0) return;
  mudar(envios.filter((e) => !ids.includes(e.mensagem.id)));
}

// Chamada no logout (AuthContext).
export function limparEnvios(): void {
  mudar([]);
}

export function useEnviosLocais(): EnvioLocal[] {
  return useSyncExternalStore(
    (o) => {
      ouvintes.add(o);
      return () => ouvintes.delete(o);
    },
    () => envios,
    () => envios
  );
}

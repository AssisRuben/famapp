import type { AudioGravado, EstadoTocador, Gravacao, Tocador } from './audioChat';

// Navegador: MediaRecorder e <audio> direto, sem depender do expo-audio.
// As funções espelham audioChat.ts.

export type { AudioGravado, EstadoTocador, Gravacao, Tocador };

const FORMATOS = [
  { mime: 'audio/webm;codecs=opus', extensao: 'webm' },
  { mime: 'audio/ogg;codecs=opus', extensao: 'ogg' },
  { mime: 'audio/mp4', extensao: 'm4a' },
];

function formatoSuportado() {
  return FORMATOS.find((f) => MediaRecorder.isTypeSupported(f.mime)) ?? null;
}

export function suportaGravar(): boolean {
  // mediaDevices só existe em página segura (https ou localhost)
  return typeof MediaRecorder !== 'undefined' && !!navigator.mediaDevices?.getUserMedia && formatoSuportado() != null;
}

export function suportaTocar(): boolean {
  return true;
}

export async function iniciarGravacao(): Promise<Gravacao> {
  const formato = formatoSuportado();
  if (!formato) throw new Error('Este navegador não grava áudio. Use o Chrome ou o Edge.');

  let stream: MediaStream;
  try {
    stream = await navigator.mediaDevices.getUserMedia({ audio: true });
  } catch (erro) {
    const nome = erro instanceof Error ? erro.name : '';
    throw new Error(
      nome === 'NotFoundError'
        ? 'Nenhum microfone encontrado neste computador.'
        : 'Libere o microfone para este site no navegador (ícone ao lado do endereço).'
    );
  }

  const partes: Blob[] = [];
  const gravador = new MediaRecorder(stream, { mimeType: formato.mime, audioBitsPerSecond: 32000 });
  gravador.ondataavailable = (e) => {
    if (e.data.size > 0) partes.push(e.data);
  };
  const soltarMicrofone = () => stream.getTracks().forEach((t) => t.stop());
  const encerrar = () =>
    new Promise<void>((resolve) => {
      if (gravador.state === 'inactive') {
        resolve();
        return;
      }
      gravador.onstop = () => resolve();
      gravador.stop();
    }).finally(soltarMicrofone);

  gravador.start();
  const inicio = Date.now();

  return {
    async parar() {
      const segundos = Math.max(1, Math.round((Date.now() - inicio) / 1000));
      await encerrar();
      const mime = formato.mime.split(';')[0];
      const blob = new Blob(partes, { type: mime });
      if (blob.size === 0) throw new Error('A gravação ficou vazia. Confira o microfone e tente de novo.');
      return { uri: URL.createObjectURL(blob), mime, extensao: formato.extensao, segundos };
    },
    cancelar: encerrar,
  };
}

export function criarTocador(url: string, aoMudar: (estado: EstadoTocador) => void): Tocador {
  const audio = new Audio(url);
  let erro = false;
  const avisar = () =>
    aoMudar({
      tocando: !audio.paused && !audio.ended,
      posicao: audio.ended ? 0 : audio.currentTime,
      // áudio gravado no Chrome (webm) não traz duração: vem Infinity
      duracao: Number.isFinite(audio.duration) ? audio.duration : 0,
      erro,
    });
  const aoErro = () => {
    erro = true;
    avisar();
  };
  const eventos = ['timeupdate', 'play', 'pause', 'ended', 'loadedmetadata'] as const;
  eventos.forEach((e) => audio.addEventListener(e, avisar));
  audio.addEventListener('error', aoErro);

  return {
    tocar: () => {
      audio.play().catch((e) => {
        if (e?.name !== 'AbortError') aoErro();
      });
    },
    pausar: () => audio.pause(),
    liberar: () => {
      eventos.forEach((e) => audio.removeEventListener(e, avisar));
      audio.removeEventListener('error', aoErro);
      audio.pause();
      audio.removeAttribute('src');
      audio.load();
    },
  };
}

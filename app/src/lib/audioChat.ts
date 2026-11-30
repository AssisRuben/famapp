import { Platform } from 'react-native';
import { requireOptionalNativeModule } from 'expo';
import type * as ExpoAudio from 'expo-audio';

// Versão Android/iOS. No navegador vale audioChat.web.ts (mesmas funções).

export interface AudioGravado {
  uri: string;
  mime: string;
  extensao: string;
  segundos: number;
}

export interface Gravacao {
  parar(): Promise<AudioGravado>;
  cancelar(): Promise<void>;
}

export interface EstadoTocador {
  tocando: boolean;
  posicao: number;
  duracao: number;
  erro: boolean;
}

export interface Tocador {
  tocar(): void;
  pausar(): void;
  liberar(): void;
}

// expo-audio é nativo e explode já no import se o APK instalado for
// anterior a ele — por isso o require tardio, e só se o módulo existir.
// Assim a atualização OTA não quebra quem ainda está no APK antigo.
const TEM_MODULO = requireOptionalNativeModule('ExpoAudio') != null;

function carregar(): typeof ExpoAudio {
  // eslint-disable-next-line @typescript-eslint/no-var-requires
  return require('expo-audio');
}

export function suportaGravar(): boolean {
  return TEM_MODULO;
}

export function suportaTocar(): boolean {
  return TEM_MODULO;
}

// Android grava em AAC ADTS e não em .m4a: a Evolution converte lendo o
// arquivo em fluxo, e o .m4a do Android guarda o índice no final — a
// conversão falha porque não dá pra voltar e ler.
function opcoesGravacao(audio: typeof ExpoAudio) {
  const comum = { sampleRate: 44100, numberOfChannels: 1, bitRate: 32000, isMeteringEnabled: false };
  return Platform.OS === 'android'
    ? { ...comum, extension: '.aac', outputFormat: 'aac_adts', audioEncoder: 'aac' }
    : {
        ...comum,
        extension: '.m4a',
        outputFormat: audio.IOSOutputFormat.MPEG4AAC,
        audioQuality: audio.AudioQuality.MEDIUM,
      };
}

export async function iniciarGravacao(): Promise<Gravacao> {
  const audio = carregar();
  const permissao = await audio.requestRecordingPermissionsAsync();
  if (!permissao.granted) {
    throw new Error('Libere o microfone para o app nas configurações do celular.');
  }
  await audio.setAudioModeAsync({ allowsRecording: true, playsInSilentMode: true });

  // mesmo construtor que o hook useAudioRecorder usa por dentro; aqui
  // fora de componente, a liberação é por nossa conta (encerrar).
  const gravador = new audio.AudioModule.AudioRecorder(opcoesGravacao(audio) as never);
  const encerrar = async () => {
    await audio.setAudioModeAsync({ allowsRecording: false }).catch(() => {});
    gravador.release();
  };

  try {
    await gravador.prepareToRecordAsync();
    gravador.record();
  } catch (erro) {
    await encerrar();
    throw erro;
  }
  const inicio = Date.now();

  return {
    async parar() {
      const segundos = Math.max(1, Math.round((Date.now() - inicio) / 1000));
      try {
        await gravador.stop();
        const uri = gravador.uri;
        if (!uri) throw new Error('A gravação não foi salva. Tente de novo.');
        return Platform.OS === 'android'
          ? { uri, mime: 'audio/aac', extensao: 'aac', segundos }
          : { uri, mime: 'audio/mp4', extensao: 'm4a', segundos };
      } finally {
        await encerrar();
      }
    },
    async cancelar() {
      await gravador.stop().catch(() => {});
      await encerrar();
    },
  };
}

export function criarTocador(url: string, aoMudar: (estado: EstadoTocador) => void): Tocador {
  const player = carregar().createAudioPlayer(url, { updateInterval: 250 });
  let terminou = false;
  const assinatura = player.addListener('playbackStatusUpdate', (s) => {
    if (s.didJustFinish) terminou = true;
    aoMudar({
      tocando: s.playing && !s.didJustFinish,
      posicao: s.didJustFinish ? 0 : s.currentTime,
      duracao: Number.isFinite(s.duration) ? s.duration : 0,
      erro: s.error != null,
    });
  });
  return {
    tocar() {
      // no fim do áudio o player fica parado na última posição
      if (terminou) {
        terminou = false;
        player.seekTo(0).then(() => player.play()).catch(() => {});
        return;
      }
      player.play();
    },
    pausar: () => player.pause(),
    liberar() {
      assinatura.remove();
      player.remove();
    },
  };
}

import { requireOptionalNativeModule } from 'expo';
import { File as ExpoFile } from 'expo-file-system';
import type * as Manipulator from 'expo-image-manipulator';

// Android/iOS. No navegador vale reduzirFoto.web.ts.

export interface FotoReduzida {
  uri: string;
  mime: 'image/jpeg' | 'image/png';
}

// O WhatsApp reduz pra essa faixa de qualquer jeito; mandar maior só
// deixa o envio lento. Continua legível pra receita.
const LADO_MAXIMO = 1600;
const QUALIDADE = 0.8;

// Nativo que o APK antigo não tem: sem ele, manda a foto como veio.
const TEM_MODULO = requireOptionalNativeModule('ExpoImageManipulator') != null;

export async function reduzirFoto(uri: string): Promise<FotoReduzida> {
  const original: FotoReduzida = { uri, mime: /\.png$/i.test(uri) ? 'image/png' : 'image/jpeg' };
  if (!TEM_MODULO) return original;
  try {
    // eslint-disable-next-line @typescript-eslint/no-var-requires
    const { ImageManipulator, SaveFormat }: typeof Manipulator = require('expo-image-manipulator');
    const contexto = ImageManipulator.manipulate(uri);
    let imagem = await contexto.renderAsync();
    if (Math.max(imagem.width, imagem.height) > LADO_MAXIMO) {
      contexto.resize(imagem.width >= imagem.height ? { width: LADO_MAXIMO } : { height: LADO_MAXIMO });
      imagem = await contexto.renderAsync();
    }
    const salva = await imagem.saveAsync({ compress: QUALIDADE, format: SaveFormat.JPEG });
    return { uri: salva.uri, mime: 'image/jpeg' };
  } catch {
    return original; // reduzir é otimização: nunca impede o envio
  }
}

export async function tamanhoArquivo(uri: string): Promise<number | null> {
  try {
    return new ExpoFile(uri).size ?? null;
  } catch {
    return null;
  }
}

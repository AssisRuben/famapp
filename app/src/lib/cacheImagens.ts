import AsyncStorage from '@react-native-async-storage/async-storage';
import { requireOptionalNativeModule } from 'expo';
import type * as ExpoImage from 'expo-image';

// Cache em disco das fotos do chat no celular (expo-image). No navegador
// quem guarda é o próprio navegador, por 1 h: cacheImagens.web.ts é vazio.

const CHAVE_LIMPEZA = '@farmapp/chat-cache-limpo-em';
const DIAS = 7;
export const TEM_EXPO_IMAGE = requireOptionalNativeModule('ExpoImage') != null;

// São fotos de receita: apaga tudo no logout e, de qualquer forma, a cada 7 dias.
export async function limparCacheImagens(): Promise<void> {
  if (!TEM_EXPO_IMAGE) return;
  // eslint-disable-next-line @typescript-eslint/no-var-requires
  const { Image }: typeof ExpoImage = require('expo-image');
  await Promise.all([Image.clearDiskCache(), Image.clearMemoryCache()]);
  await AsyncStorage.setItem(CHAVE_LIMPEZA, String(Date.now()));
}

export async function limparCacheVencido(): Promise<void> {
  if (!TEM_EXPO_IMAGE) return;
  const ultima = Number(await AsyncStorage.getItem(CHAVE_LIMPEZA));
  if (!ultima) {
    await AsyncStorage.setItem(CHAVE_LIMPEZA, String(Date.now()));
    return;
  }
  if (Date.now() - ultima > DIAS * 86400000) await limparCacheImagens();
}

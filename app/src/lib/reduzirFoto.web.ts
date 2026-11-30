import type { FotoReduzida } from './reduzirFoto';

// Navegador: reduz com canvas, sem biblioteca. Espelha reduzirFoto.ts.

export type { FotoReduzida };

const LADO_MAXIMO = 1600;
const QUALIDADE = 0.8;

export async function reduzirFoto(uri: string): Promise<FotoReduzida> {
  const original = await (await fetch(uri)).blob();
  const servePuro = original.type === 'image/jpeg' || original.type === 'image/png';

  let imagem: ImageBitmap;
  try {
    // from-image: respeita a rotação gravada pelo celular
    imagem = await createImageBitmap(original, { imageOrientation: 'from-image' });
  } catch {
    if (servePuro) return { uri, mime: original.type as FotoReduzida['mime'] };
    throw new Error('Não foi possível ler essa foto. Envie em JPG ou PNG.');
  }

  const escala = Math.min(1, LADO_MAXIMO / Math.max(imagem.width, imagem.height));
  const tela = document.createElement('canvas');
  tela.width = Math.max(1, Math.round(imagem.width * escala));
  tela.height = Math.max(1, Math.round(imagem.height * escala));
  const pincel = tela.getContext('2d');
  if (!pincel) {
    imagem.close();
    if (servePuro) return { uri, mime: original.type as FotoReduzida['mime'] };
    throw new Error('Não foi possível ler essa foto. Envie em JPG ou PNG.');
  }
  // JPEG não tem transparência: sem isso, o fundo de um PNG sairia preto
  pincel.fillStyle = '#FFFFFF';
  pincel.fillRect(0, 0, tela.width, tela.height);
  pincel.drawImage(imagem, 0, 0, tela.width, tela.height);
  imagem.close();

  const reduzida = await new Promise<Blob | null>((resolve) => tela.toBlob(resolve, 'image/jpeg', QUALIDADE));
  if (!reduzida || (servePuro && escala === 1 && reduzida.size >= original.size)) {
    if (servePuro) return { uri, mime: original.type as FotoReduzida['mime'] };
    throw new Error('Não foi possível ler essa foto. Envie em JPG ou PNG.');
  }
  return { uri: URL.createObjectURL(reduzida), mime: 'image/jpeg' };
}

export async function tamanhoArquivo(uri: string): Promise<number | null> {
  return (await (await fetch(uri)).blob()).size;
}

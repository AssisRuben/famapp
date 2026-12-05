import { requireOptionalNativeModule } from 'expo';

// Capa (1ª página) do PDF antes de enviar, como no WhatsApp.
export interface CapaPdf {
  // imagem JPG da 1ª página
  uri: string;
  largura: number;
  altura: number;
  paginas: number;
}

// Android: módulo nativo app/modules/capa-pdf (PdfRenderer do próprio
// Android). APK antigo não tem o módulo: fica o ícone, sem erro. No
// navegador vale capaPdf.web.ts.
const LARGURA = 720;

interface ModuloCapaPdf {
  gerar(uri: string, largura: number): Promise<CapaPdf>;
}

const modulo = requireOptionalNativeModule<ModuloCapaPdf>('CapaPdf');

export function suportaCapaPdf(): boolean {
  return modulo != null;
}

// null = não deu (sem o módulo, PDF com senha ou corrompido): fica o ícone.
export async function gerarCapaPdf(uri: string): Promise<CapaPdf | null> {
  if (!modulo) return null;
  return modulo.gerar(uri, LARGURA);
}

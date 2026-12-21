import React, { useEffect, useRef, useState } from 'react';
import { ImagemChat } from './ImagemChat';
import {
  ActivityIndicator,
  Image,
  KeyboardAvoidingView,
  Linking,
  Modal,
  Platform,
  Pressable,
  StyleSheet,
  Text,
  TextInput,
  View,
} from 'react-native';
import { Ionicons } from '@expo/vector-icons';
import { colors } from '../theme/colors';
import { alertar } from '../lib/alert';
import { AudioGravado, criarTocador, EstadoTocador, Gravacao, iniciarGravacao, suportaTocar, Tocador } from '../lib/audioChat';
import { ArquivoEscolhido, esquecerUrl, urlMidia, useUrlMidia } from '../lib/midiaChat';
import { CapaPdf, gerarCapaPdf, suportaCapaPdf } from '../lib/capaPdf';
import { MensagemChat } from '../types/domain';

const MAX_SEGUNDOS = 300;

function relogio(segundos: number): string {
  const s = Math.max(0, Math.floor(segundos));
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`;
}

const mensagemErro = (erro: unknown) => (erro instanceof Error ? erro.message : 'Tente novamente.');

async function abrirArquivo(path: string): Promise<void> {
  try {
    await Linking.openURL(await urlMidia(path));
  } catch {
    alertar('Não foi possível abrir', 'Tente novamente em instantes.');
  }
}

const NOME_TIPO: Record<string, string> = {
  imagem: 'Imagem',
  audio: 'Áudio',
  video: 'Vídeo',
  documento: 'Documento',
  figurinha: 'Figurinha',
};

// ---------- MÍDIA DENTRO DO BALÃO ----------

interface MidiaBalaoProps {
  mensagem: MensagemChat;
  aoBaixarDeNovo: () => void;
}

export function MidiaBalao({ mensagem: m, aoBaixarDeNovo }: MidiaBalaoProps) {
  const nome = NOME_TIPO[m.tipo];
  if (m.midiaStatus === 'falhou') {
    return (
      <View>
        <Text style={styles.aviso}>{nome} não pôde ser carregado aqui. Veja no celular da loja.</Text>
        <Pressable onPress={aoBaixarDeNovo} hitSlop={6}>
          <Text style={styles.acao}>Tentar carregar</Text>
        </Pressable>
      </View>
    );
  }
  if (m.midiaStatus === 'apagada') return <Text style={styles.aviso}>{nome} · apagado pelo prazo de guarda</Text>;
  if (m.midiaStatus == null) return <Text style={styles.aviso}>{nome} · veja no celular da loja</Text>;
  if (m.midiaStatus !== 'pronta' || !m.midiaPath) {
    return (
      <View style={styles.linha}>
        <ActivityIndicator size="small" />
        <Text style={styles.aviso}>Carregando {nome.toLowerCase()}…</Text>
      </View>
    );
  }
  if (m.tipo === 'imagem' || m.tipo === 'figurinha') {
    return <ImagemBalao path={m.midiaPath} figurinha={m.tipo === 'figurinha'} />;
  }
  if (m.tipo === 'audio') return <AudioBalao path={m.midiaPath} segundos={m.midiaSegundos} />;

  const path = m.midiaPath;
  return (
    <Pressable style={styles.arquivo} onPress={() => abrirArquivo(path)} accessibilityLabel={`Abrir ${nome}`}>
      <Ionicons name={m.tipo === 'video' ? 'play-circle' : 'document-text'} size={30} color={colors.navy} />
      <View style={styles.arquivoInfo}>
        <Text style={styles.arquivoNome} numberOfLines={2}>
          {m.tipo === 'documento' ? m.midiaNome || m.texto || nome : nome}
        </Text>
        <Text style={styles.acaoPequena}>Toque para abrir</Text>
      </View>
    </Pressable>
  );
}

function ImagemBalao({ path, figurinha }: { path: string; figurinha: boolean }) {
  const { url, falhou, renovar } = useUrlMidia(path);
  const [ampliada, setAmpliada] = useState(false);
  const estilo = figurinha ? styles.figurinha : styles.imagem;
  if (falhou) return <Text style={styles.aviso}>Não foi possível mostrar a imagem agora.</Text>;
  if (!url) {
    return (
      <View style={[estilo, styles.centro]}>
        <ActivityIndicator />
      </View>
    );
  }
  return (
    <>
      <Pressable onPress={() => setAmpliada(true)} accessibilityLabel="Ampliar imagem">
        <ImagemChat url={url} path={path} estilo={estilo} ajuste={figurinha ? 'contain' : 'cover'} aoErro={renovar} />
      </Pressable>
      {ampliada && (
        <Modal visible transparent animationType="fade" onRequestClose={() => setAmpliada(false)}>
          <Pressable style={styles.visor} onPress={() => setAmpliada(false)}>
            <ImagemChat url={url} path={path} estilo={styles.visorImagem} ajuste="contain" />
            <View style={styles.visorBarra}>
              <Pressable onPress={() => abrirArquivo(path)} hitSlop={8} accessibilityLabel="Abrir imagem original">
                <Ionicons name="open-outline" size={26} color={colors.white} />
              </Pressable>
              <Pressable onPress={() => setAmpliada(false)} hitSlop={8} accessibilityLabel="Fechar imagem">
                <Ionicons name="close" size={30} color={colors.white} />
              </Pressable>
            </View>
          </Pressable>
        </Modal>
      )}
    </>
  );
}

// Um áudio de cada vez: dar play em outro pausa o anterior.
let tocadorAtual: Tocador | null = null;

function AudioBalao({ path, segundos }: { path: string; segundos: number | null }) {
  const [estado, setEstado] = useState<EstadoTocador>({ tocando: false, posicao: 0, duracao: 0, erro: false });
  const [carregando, setCarregando] = useState(false);
  const tocador = useRef<Tocador | null>(null);
  const montado = useRef(true);

  useEffect(() => {
    montado.current = true;
    return () => {
      montado.current = false;
      if (tocadorAtual === tocador.current) tocadorAtual = null;
      tocador.current?.liberar();
      tocador.current = null;
    };
  }, []);

  const alternar = async () => {
    // APK antigo sem o tocador: abre no navegador do celular
    if (!suportaTocar()) {
      abrirArquivo(path);
      return;
    }
    if (estado.tocando) {
      tocador.current?.pausar();
      return;
    }
    if (estado.erro) {
      // link vencido ou original apagado: descarta e busca outro
      tocador.current?.liberar();
      tocador.current = null;
      esquecerUrl(path);
    }
    if (!tocador.current) {
      setCarregando(true);
      try {
        const url = await urlMidia(path);
        if (!montado.current) return;
        tocador.current = criarTocador(url, (e) => montado.current && setEstado(e));
      } catch {
        alertar('Não foi possível abrir o áudio', 'Tente novamente em instantes.');
        return;
      } finally {
        if (montado.current) setCarregando(false);
      }
    }
    if (tocadorAtual && tocadorAtual !== tocador.current) tocadorAtual.pausar();
    tocadorAtual = tocador.current;
    tocador.current.tocar();
  };

  const total = estado.duracao || segundos || 0;
  const progresso = total > 0 ? Math.min(1, estado.posicao / total) : 0;
  return (
    <View>
      <View style={styles.audio}>
        <Pressable
          style={styles.audioBotao}
          onPress={alternar}
          disabled={carregando}
          accessibilityLabel={estado.tocando ? 'Pausar áudio' : 'Ouvir áudio'}
        >
          {carregando ? (
            <ActivityIndicator size="small" color={colors.white} />
          ) : (
            <Ionicons name={estado.tocando ? 'pause' : 'play'} size={18} color={colors.white} />
          )}
        </Pressable>
        <View style={styles.trilha}>
          <View style={[styles.trilhaCheia, { width: `${progresso * 100}%` }]} />
        </View>
        <Text style={styles.audioTempo}>{relogio(estado.posicao > 0 ? estado.posicao : total)}</Text>
      </View>
      {estado.erro && (
        <Pressable onPress={() => abrirArquivo(path)} hitSlop={6}>
          <Text style={styles.acao}>Não tocou aqui. Abrir em outra janela</Text>
        </Pressable>
      )}
    </View>
  );
}

// ---------- GRAVAR VOZ ----------

interface GravadorProps {
  ativa: boolean;
  aoFechar: () => void;
  aoEnviar: (audio: AudioGravado) => void;
}

// Monta já gravando; fecha ao cancelar ou ao mandar pra fila local
// (lib/enviosChat.ts), que cuida de falha e nova tentativa.
export function GravadorAudio({ ativa, aoFechar, aoEnviar }: GravadorProps) {
  const [fase, setFase] = useState<'iniciando' | 'gravando' | 'pronto' | 'enviando'>('iniciando');
  const [segundos, setSegundos] = useState(0);
  const gravacao = useRef<Gravacao | null>(null);
  const pronto = useRef<AudioGravado | null>(null);
  const fechado = useRef(false);

  useEffect(() => {
    fechado.current = false;
    iniciarGravacao()
      .then((g) => {
        // saiu da conversa enquanto o sistema pedia permissão
        if (fechado.current) {
          g.cancelar().catch(() => {});
          return;
        }
        gravacao.current = g;
        setFase('gravando');
      })
      .catch((e) => {
        if (fechado.current) return;
        alertar('Não foi possível gravar', mensagemErro(e));
        aoFechar();
      });
    return () => {
      fechado.current = true;
      gravacao.current?.cancelar().catch(() => {});
      gravacao.current = null;
    };
  }, []);

  const parar = async (): Promise<AudioGravado | null> => {
    const g = gravacao.current;
    if (!g) return pronto.current;
    gravacao.current = null;
    pronto.current = await g.parar();
    return pronto.current;
  };

  const pararERevisar = () => {
    parar()
      .then(() => !fechado.current && setFase('pronto'))
      .catch((e) => {
        if (fechado.current) return;
        alertar('Não foi possível gravar', mensagemErro(e));
        aoFechar();
      });
  };

  useEffect(() => {
    if (fase !== 'gravando') return;
    const inicio = Date.now();
    const timer = setInterval(() => setSegundos((Date.now() - inicio) / 1000), 250);
    return () => clearInterval(timer);
  }, [fase]);

  // Chegou no limite ou a pessoa saiu da tela: para, mas não descarta.
  useEffect(() => {
    if (fase === 'gravando' && (segundos >= MAX_SEGUNDOS || !ativa)) pararERevisar();
  }, [fase, segundos, ativa]);

  const enviar = async () => {
    setFase('enviando');
    try {
      const audio = await parar();
      if (!audio) throw new Error('A gravação se perdeu. Grave de novo.');
      aoEnviar(audio);
      if (!fechado.current) aoFechar();
    } catch (e) {
      alertar('Áudio não enviado', mensagemErro(e));
      if (fechado.current) return;
      if (pronto.current) setFase('pronto');
      else aoFechar();
    }
  };

  const ocupado = fase === 'iniciando' || fase === 'enviando';
  return (
    <View style={styles.gravador}>
      <Pressable onPress={aoFechar} disabled={fase === 'enviando'} hitSlop={8} accessibilityLabel="Descartar áudio">
        <Ionicons name="trash-outline" size={24} color={colors.red} />
      </Pressable>
      <View style={styles.gravadorMeio}>
        {fase === 'gravando' && <View style={styles.pontoGravando} />}
        <Text style={styles.gravadorTexto}>
          {fase === 'iniciando'
            ? 'Preparando o microfone…'
            : fase === 'enviando'
              ? 'Enviando áudio…'
              : `${fase === 'gravando' ? 'Gravando' : 'Áudio gravado'} ${relogio(segundos)}`}
        </Text>
      </View>
      <Pressable
        style={[styles.enviar, ocupado && styles.desabilitado]}
        onPress={enviar}
        disabled={ocupado}
        accessibilityLabel="Enviar áudio"
      >
        {fase === 'enviando' ? (
          <ActivityIndicator color={colors.white} size="small" />
        ) : (
          <Ionicons name="send" size={20} color={colors.white} />
        )}
      </Pressable>
    </View>
  );
}

// ---------- CONFERIR FOTO/PDF ANTES DE ENVIAR ----------

interface PreviaProps {
  arquivo: ArquivoEscolhido;
  destinatario: string;
  aoFechar: () => void;
  aoEnviar: (legenda: string) => void;
}

function formatarTamanho(bytes: number): string {
  if (bytes < 1024 * 1024) return `${Math.max(1, Math.round(bytes / 1024))} kB`;
  return `${(bytes / (1024 * 1024)).toFixed(1).replace('.', ',')} MB`;
}

export function PreviaArquivo({ arquivo, destinatario, aoFechar, aoEnviar }: PreviaProps) {
  const [legenda, setLegenda] = useState('');
  const ehPdf = arquivo.mime === 'application/pdf';
  // undefined = desenhando; null = não deu (fica o ícone)
  const [capa, setCapa] = useState<CapaPdf | null | undefined>(ehPdf && suportaCapaPdf() ? undefined : null);

  useEffect(() => {
    if (capa !== undefined) return;
    let vivo = true;
    gerarCapaPdf(arquivo.uri)
      .catch(() => null)
      .then((c) => vivo && setCapa(c));
    return () => {
      vivo = false;
    };
  }, [arquivo.uri]);

  const detalhes = [
    capa?.paginas ? (capa.paginas === 1 ? '1 página' : `${capa.paginas} páginas`) : null,
    'PDF',
    arquivo.tamanho ? formatarTamanho(arquivo.tamanho) : null,
  ]
    .filter(Boolean)
    .join(' · ');

  const enviar = () => {
    aoEnviar(legenda.trim());
    aoFechar();
  };

  return (
    <Modal visible transparent animationType="fade" onRequestClose={aoFechar}>
      {/* Modal fica fora do KeyboardAvoidingView do chat: sem este, a legenda
          ficava debaixo do teclado no Android. */}
      <KeyboardAvoidingView style={styles.previaTeclado} behavior={Platform.OS === 'ios' ? 'padding' : 'height'}>
      <View style={styles.previaFundo}>
        <View style={styles.previa}>
          <Text style={styles.previaTitulo} numberOfLines={1}>
            Enviar para {destinatario}
          </Text>
          {arquivo.mime.startsWith('image/') ? (
            <Image source={{ uri: arquivo.uri }} style={styles.previaImagem} resizeMode="contain" />
          ) : (
            <>
              {capa === undefined ? (
                <View style={[styles.previaCapa, styles.centro]}>
                  <ActivityIndicator />
                </View>
              ) : capa ? (
                <View style={styles.previaCapa}>
                  <Image source={{ uri: capa.uri }} style={styles.previaCapaImagem} resizeMode="contain" />
                </View>
              ) : null}
              <View style={styles.arquivo}>
                <Ionicons name="document-text" size={30} color={colors.navy} />
                <View style={styles.arquivoInfo}>
                  <Text style={styles.arquivoNome} numberOfLines={2}>
                    {arquivo.nome}
                  </Text>
                  {ehPdf && <Text style={styles.arquivoDetalhe}>{detalhes}</Text>}
                </View>
              </View>
            </>
          )}
          <TextInput
            style={styles.previaLegenda}
            placeholder="Legenda (opcional)"
            placeholderTextColor={colors.textMuted}
            value={legenda}
            onChangeText={setLegenda}
            maxLength={1000}
            multiline
          />
          <View style={styles.previaBotoes}>
            <Pressable style={styles.previaBotao} onPress={aoFechar}>
              <Text style={styles.previaBotaoTexto}>Cancelar</Text>
            </Pressable>
            <Pressable style={[styles.previaBotao, styles.previaBotaoForte]} onPress={enviar}>
              <Text style={[styles.previaBotaoTexto, styles.previaBotaoTextoForte]}>Enviar</Text>
            </Pressable>
          </View>
        </View>
      </View>
      </KeyboardAvoidingView>
    </Modal>
  );
}

const styles = StyleSheet.create({
  linha: { flexDirection: 'row', alignItems: 'center', gap: 8 },
  centro: { alignItems: 'center', justifyContent: 'center' },
  desabilitado: { opacity: 0.45 },
  aviso: { fontSize: 13, fontStyle: 'italic', color: colors.textSecondary },
  acao: { color: colors.navy, fontWeight: '700', fontSize: 13, marginTop: 4 },
  acaoPequena: { fontSize: 11, color: colors.textSecondary, marginTop: 1 },
  imagem: { width: 220, height: 220, borderRadius: 8, backgroundColor: colors.border, marginBottom: 4 },
  figurinha: { width: 120, height: 120, marginBottom: 4 },
  arquivo: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 10,
    minWidth: 180,
    padding: 8,
    borderRadius: 8,
    backgroundColor: 'rgba(0,48,104,0.06)',
    marginBottom: 4,
  },
  arquivoInfo: { flexShrink: 1 },
  arquivoNome: { fontSize: 14, fontWeight: '600', color: colors.textPrimary },
  audio: { flexDirection: 'row', alignItems: 'center', gap: 10, width: 220, paddingVertical: 2 },
  audioBotao: {
    width: 36,
    height: 36,
    borderRadius: 18,
    backgroundColor: colors.navy,
    alignItems: 'center',
    justifyContent: 'center',
  },
  audioTempo: { fontSize: 12, color: colors.textSecondary, minWidth: 34, textAlign: 'right' },
  trilha: { flex: 1, height: 4, borderRadius: 2, backgroundColor: 'rgba(0,48,104,0.18)', overflow: 'hidden' },
  trilhaCheia: { height: 4, backgroundColor: colors.navy },
  visor: { flex: 1, backgroundColor: 'rgba(0,0,0,0.92)', alignItems: 'center', justifyContent: 'center' },
  visorImagem: { width: '100%', height: '85%' },
  visorBarra: { position: 'absolute', top: 44, right: 20, flexDirection: 'row', alignItems: 'center', gap: 22 },
  gravador: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 14,
    paddingVertical: 10,
    paddingHorizontal: 14,
    backgroundColor: colors.white,
    borderTopWidth: 1,
    borderTopColor: colors.border,
  },
  gravadorMeio: { flex: 1, flexDirection: 'row', alignItems: 'center', gap: 8 },
  gravadorTexto: { fontSize: 15, color: colors.textPrimary },
  pontoGravando: { width: 10, height: 10, borderRadius: 5, backgroundColor: colors.red },
  enviar: {
    width: 42,
    height: 42,
    borderRadius: 21,
    backgroundColor: colors.success,
    alignItems: 'center',
    justifyContent: 'center',
  },
  previaFundo: {
    flex: 1,
    backgroundColor: 'rgba(0,0,0,0.5)',
    alignItems: 'center',
    justifyContent: 'center',
    padding: 16,
  },
  previaTeclado: { flex: 1 },
  // maxHeight + flexShrink na imagem/capa: com o teclado aberto a prévia
  // encolhe a imagem em vez de empurrar legenda e botões para fora da tela.
  previa: { width: '100%', maxWidth: 460, maxHeight: '100%', backgroundColor: colors.white, borderRadius: 14, padding: 16, gap: 12 },
  previaTitulo: { fontSize: 16, fontWeight: '700', color: colors.textPrimary },
  previaImagem: { width: '100%', height: 300, flexShrink: 1, minHeight: 80, borderRadius: 8, backgroundColor: colors.background },
  // capa do PDF: folha branca sobre fundo cinza, como no WhatsApp
  previaCapa: {
    height: 320,
    flexShrink: 1,
    minHeight: 80,
    borderRadius: 8,
    backgroundColor: colors.background,
    borderWidth: 1,
    borderColor: colors.border,
    padding: 8,
  },
  previaCapaImagem: { width: '100%', height: '100%' },
  arquivoDetalhe: { fontSize: 12, color: colors.textSecondary, marginTop: 2 },
  previaLegenda: {
    backgroundColor: colors.background,
    borderRadius: 8,
    borderWidth: 1,
    borderColor: colors.border,
    paddingHorizontal: 12,
    paddingVertical: 9,
    maxHeight: 100,
    fontSize: 14,
    color: colors.textPrimary,
  },
  previaBotoes: { flexDirection: 'row', justifyContent: 'flex-end', gap: 10 },
  previaBotao: {
    minWidth: 96,
    alignItems: 'center',
    borderRadius: 8,
    borderWidth: 1,
    borderColor: colors.navy,
    paddingVertical: 10,
    paddingHorizontal: 14,
  },
  previaBotaoForte: { backgroundColor: colors.success, borderColor: colors.success },
  previaBotaoTexto: { color: colors.navy, fontWeight: '700', fontSize: 14 },
  previaBotaoTextoForte: { color: colors.white },
});

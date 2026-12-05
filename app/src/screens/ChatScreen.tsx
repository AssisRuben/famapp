import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  ActivityIndicator,
  BackHandler,
  FlatList,
  KeyboardAvoidingView,
  Modal,
  Platform,
  Pressable,
  StyleSheet,
  Switch,
  Text,
  TextInput,
  useWindowDimensions,
  View,
  ViewToken,
} from 'react-native';
import { useIsFocused, useRoute } from '@react-navigation/native';
import { Ionicons } from '@expo/vector-icons';
import { useAuth } from '../context/AuthContext';
import { GravadorAudio, MidiaBalao, PreviaArquivo } from '../components/ChatMidia';
import { PainelCliente } from '../components/PainelClienteChat';
import { GerenciarRespostas, SugestoesRespostas } from '../components/RespostasRapidas';
import { AvatarConversa } from '../components/AvatarConversa';
import { pedirFotos } from '../lib/fotosChat';
import { repository } from '../data';
import { colors } from '../theme/colors';
import { alertar, confirmar } from '../lib/alert';
import { limparCacheVencido } from '../lib/cacheImagens';
import { INTERVALO_RECARGA_MS, ouvirChat } from '../lib/chatNaoLidas';
import { chaveMensagem, ehEnvioLocal, enviarMidia, removerEnvios, tentarEnvioDeNovo, useEnviosLocais } from '../lib/enviosChat';
import { aplicar, reaproveitar } from '../lib/mesclar';
import { suportaGravar } from '../lib/audioChat';
import { ArquivoEscolhido, escolherFoto, escolherPdf, preCarregarUrls, suportaDocumento } from '../lib/midiaChat';
import { nomeCurto } from '../lib/format';
import { comandoNoCursor, filtrarRespostas, inserirResposta, preencherResposta, primeiroNome } from '../lib/respostasRapidas';
import { ClienteBusca, ConversaChat, MensagemChat, MudancaChat, RespostaRapida, StatusChat } from '../types/domain';

// A partir daqui (PC do balcão) lista e conversa ficam lado a lado.
const LARGURA_DUAS_COLUNAS = 800;
// E a partir daqui o painel do cliente fica ao lado da conversa.
const LARGURA_TRES_COLUNAS = 1200;
const PAGINA_MENSAGENS = 50;
// conta como "na tela" com metade do item à vista
const VISIBILIDADE = { itemVisiblePercentThreshold: 50 };
const SEM_MENSAGENS: MensagemChat[] = [];

type Filtro = 'esperando' | 'fila' | 'minhas' | 'todas';

function formatarTelefone(telefone: string | null): string {
  if (!telefone) return 'Número não informado';
  const d = telefone.startsWith('55') && telefone.length >= 12 ? telefone.slice(2) : telefone;
  if (d.length !== 10 && d.length !== 11) return `+${telefone}`;
  return `(${d.slice(0, 2)}) ${d.slice(2, d.length - 4)}-${d.slice(-4)}`;
}

function nomeConversa(c: ConversaChat): string {
  if (c.nomeCliente) return nomeCurto(c.nomeCliente);
  return c.nomeWhatsapp || formatarTelefone(c.telefone);
}

const hora = (iso: string) => new Date(iso).toLocaleTimeString('pt-BR', { hour: '2-digit', minute: '2-digit' });

function rotuloDia(iso: string): string {
  const d = new Date(iso);
  const hoje = new Date();
  const ontem = new Date();
  ontem.setDate(ontem.getDate() - 1);
  if (d.toDateString() === hoje.toDateString()) return 'Hoje';
  if (d.toDateString() === ontem.toDateString()) return 'Ontem';
  return d.toLocaleDateString('pt-BR');
}

// Tipos sem arquivo pra abrir: só avisa.
const ROTULO_SEM_ARQUIVO: Partial<Record<MensagemChat['tipo'], string>> = {
  localizacao: '📍 Localização',
  contato: '👤 Contato',
  outro: 'Mensagem não suportada',
};

const mensagemErro = (erro: unknown) => (erro instanceof Error ? erro.message : 'Tente novamente.');

const porRecentes = (a: ConversaChat, b: ConversaChat) => (b.ultimaMsgEm ?? '').localeCompare(a.ultimaMsgEm ?? '');
// data como número: o texto do banco varia nas casas decimais
const porAntigas = (a: MensagemChat, b: MensagemChat) =>
  Date.parse(a.criadoEm) - Date.parse(b.criadoEm) || Number(a.id) - Number(b.id);

// Um de cada vez, na ordem: resposta velha nunca passa por cima da nova.
function usarFila() {
  const fila = useRef<Promise<unknown>>(Promise.resolve());
  return useCallback((tarefa: () => Promise<void>): Promise<void> => {
    const proxima = fila.current.then(tarefa, tarefa);
    fila.current = proxima.catch(() => {});
    return proxima;
  }, []);
}

// Função com identidade fixa que sempre enxerga o estado atual.
function usarEstavel<A extends unknown[], R>(fn: (...args: A) => R): (...args: A) => R {
  const ref = useRef(fn);
  ref.current = fn;
  return useCallback((...args: A) => ref.current(...args), []);
}

export function ChatScreen() {
  const { profile } = useAuth();
  const focado = useIsFocused();
  const { width } = useWindowDimensions();
  const duasColunas = width >= LARGURA_DUAS_COLUNAS;
  const painelAoLado = width >= LARGURA_TRES_COLUNAS;

  const [status, setStatus] = useState<StatusChat | null>(null);
  const [conversas, setConversas] = useState<ConversaChat[]>([]);
  const [carregando, setCarregando] = useState(true);
  const [erroLista, setErroLista] = useState<string | null>(null);
  // vendedor recebe conversas na distribuição: abre nas dele
  const [filtro, setFiltro] = useState<Filtro>(profile?.role === 'vendedor' ? 'minhas' : 'todas');
  const [busca, setBusca] = useState('');
  const [abertaId, setAbertaId] = useState<string | null>(null);
  // sobe a cada recarga completa; a conversa aberta recarrega junto
  const [versao, setVersao] = useState(0);
  const enfileirar = usarFila();

  const carregar = useCallback(() => {
    setVersao((v) => v + 1);
    return enfileirar(async () => {
      try {
        const [novoStatus, lista] = await Promise.all([repository.getStatusChat(), repository.getConversasChat()]);
        setStatus(novoStatus);
        setConversas((antigas) => reaproveitar(antigas, lista));
        setErroLista(null);
      } catch (erro) {
        setErroLista(mensagemErro(erro));
      } finally {
        setCarregando(false);
      }
    });
  }, [enfileirar]);

  // Só as conversas que mudaram, em vez da lista inteira.
  const atualizarConversas = useCallback(
    (ids: string[], removidas: string[]) =>
      enfileirar(async () => {
        try {
          const alteradas = ids.length > 0 ? await repository.getConversasChat(ids) : [];
          setConversas((antigas) => aplicar(antigas, alteradas, removidas, porRecentes));
        } catch {
          // a recarga de 30 s cobre
        }
      }),
    [enfileirar]
  );

  useEffect(() => {
    limparCacheVencido().catch(() => {});
  }, []);

  // Respostas rápidas ("/"): da loja + pessoais. Sem a migração, fica vazia.
  const [respostas, setRespostas] = useState<RespostaRapida[]>([]);
  const carregarRespostas = useCallback(
    () =>
      repository
        .getRespostasRapidas()
        .then(setRespostas)
        .catch(() => {}),
    []
  );
  useEffect(() => {
    if (focado) carregarRespostas();
  }, [focado, carregarRespostas]);

  // "Estou em atendimento"; null = migração de performance não instalada
  const [plantao, setPlantao] = useState<boolean | null>(null);
  useEffect(() => {
    if (!focado) return;
    repository.getPlantaoChat().then(setPlantao).catch(() => setPlantao(null));
  }, [focado]);
  const gravarPlantao = async (ativo: boolean) => {
    setPlantao(ativo);
    try {
      await repository.definirPlantaoChat(ativo);
    } catch (e) {
      setPlantao(!ativo);
      alertar('Não foi possível mudar', mensagemErro(e));
    }
  };
  // Mesma regra do banco (chat_redistribuir_de): esperando resposta ou com
  // mensagem hoje. As paradas ficam e mudam de dono quando o cliente escrever.
  const emAndamento = (c: ConversaChat) =>
    c.situacao === 'aberta' &&
    !c.naoAtendimento &&
    (c.esperandoDesde != null || (c.ultimaMsgEm != null && rotuloDia(c.ultimaMsgEm) === 'Hoje'));
  const mudarPlantao = (ativo: boolean) => {
    const passam = conversas.filter((c) => minha(c) && emAndamento(c)).length;
    if (ativo || profile?.role !== 'vendedor' || passam === 0) {
      gravarPlantao(ativo);
      return;
    }
    confirmar(
      'Sair do atendimento?',
      passam === 1
        ? 'Sua conversa em andamento vai para um colega em atendimento (ou para a fila, se não houver ninguém).'
        : `Suas ${passam} conversas em andamento vão para os colegas em atendimento (ou para a fila, se não houver ninguém).`,
      () => gravarPlantao(false),
      { textoConfirmar: 'Sair' }
    );
  };

  // veio do aviso de espera: abre direto a conversa
  const params = useRoute().params as { conversaId?: string; quando?: number } | undefined;
  useEffect(() => {
    if (params?.conversaId) setAbertaId(params.conversaId);
  }, [params?.conversaId, params?.quando]);

  // Só escuta com a tela em primeiro plano: aba oculta do navegador
  // continua montada, e recarregaria (e marcaria como lida) sem ninguém ver.
  useEffect(() => {
    if (!focado) return;
    carregar();
    const parar = ouvirChat((mudancas) => {
      if (mudancas.some((m) => m.tipo === 'tudo')) {
        carregar();
        return;
      }
      const alteradas = new Set<string>();
      const removidas = new Set<string>();
      for (const m of mudancas) {
        if (m.tipo === 'conversa') (m.removida ? removidas : alteradas).add(m.id);
      }
      removidas.forEach((id) => alteradas.delete(id));
      if (alteradas.size + removidas.size > 0) atualizarConversas([...alteradas], [...removidas]);
    });
    const intervalo = setInterval(carregar, INTERVALO_RECARGA_MS);
    return () => {
      parar();
      clearInterval(intervalo);
    };
  }, [focado, carregar, atualizarConversas]);

  const aberta = conversas.find((c) => c.id === abertaId) ?? null;

  // Botão voltar do Android: fecha a conversa em vez de sair da tela.
  useEffect(() => {
    if (!focado || !aberta || duasColunas) return;
    const sub = BackHandler.addEventListener('hardwareBackPress', () => {
      setAbertaId(null);
      return true;
    });
    return () => sub.remove();
  }, [focado, aberta, duasColunas]);

  const naFila = (c: ConversaChat) => c.responsavelId == null && c.situacao === 'aberta';
  const esperando = (c: ConversaChat) => c.esperandoDesde != null && !c.naoAtendimento;
  const minha = (c: ConversaChat) => c.responsavelId != null && c.responsavelId === profile?.id;

  const visiveis = useMemo(() => {
    const termo = busca.trim().toLowerCase();
    const digitos = termo.replace(/\D/g, '');
    return conversas.filter((c) => {
      if (filtro === 'esperando' && !esperando(c)) return false;
      if (filtro === 'fila' && !naFila(c)) return false;
      if (filtro === 'minhas' && !minha(c)) return false;
      if (!termo) return true;
      return (
        `${c.nomeCliente ?? ''} ${c.nomeWhatsapp ?? ''}`.toLowerCase().includes(termo) ||
        (digitos.length >= 3 && (c.telefone ?? '').includes(digitos))
      );
    });
  }, [conversas, filtro, busca, profile?.id]);

  const abrir = (c: ConversaChat) => setAbertaId(c.id);

  // Foto só das conversas que aparecem na tela (identidade fixa: a
  // FlatList não aceita trocar esta função).
  const aoVerConversas = useRef(({ viewableItems }: { viewableItems: ViewToken<ConversaChat>[] }) => {
    pedirFotos(viewableItems.map((v) => v.item.id));
  }).current;

  // Fila e Minhas contam conversas com mensagem NÃO LIDA (zera ao abrir);
  // Esperando conta quem está sem resposta (só zera ao responder/resolver).
  const naoLida = (c: ConversaChat) => c.naoLidas > 0;
  const filtros: { chave: Filtro; rotulo: string; total: number | null }[] = [
    { chave: 'todas', rotulo: 'Todas', total: null },
    { chave: 'esperando', rotulo: 'Esperando', total: conversas.filter(esperando).length },
    { chave: 'fila', rotulo: 'Fila', total: conversas.filter((c) => naFila(c) && naoLida(c)).length },
    { chave: 'minhas', rotulo: 'Minhas', total: conversas.filter((c) => minha(c) && naoLida(c)).length },
  ];

  const lista = (
    <View style={[styles.colunaLista, duasColunas && styles.colunaListaFixa]}>
      <Text style={styles.titulo}>Chat WhatsApp</Text>
      {plantao != null && (
        <View style={styles.plantao}>
          <View style={styles.flex}>
            <Text style={styles.plantaoTexto}>Estou em atendimento</Text>
            <Text style={styles.plantaoDetalhe}>
              {profile?.role === 'vendedor'
                ? plantao
                  ? 'Você recebe conversas novas até a loja fechar. Sem resposta em 3 min, ela passa para um colega.'
                  : 'Ligue para receber conversas. Ao desligar, as suas em andamento vão para os colegas.'
                : plantao
                  ? 'Você recebe os alertas da fila até a loja fechar.'
                  : 'Ligue para receber os alertas da fila no celular.'}
            </Text>
          </View>
          <Switch
            value={plantao}
            onValueChange={mudarPlantao}
            trackColor={{ false: colors.border, true: colors.success }}
            accessibilityLabel="Estou em atendimento"
          />
        </View>
      )}
      {status && !status.configurado && (
        <Text style={styles.avisoConexao}>O chat ainda não foi configurado: falta informar a instância da loja.</Text>
      )}
      {status?.configurado && status.conexao !== 'open' && status.conexao !== 'desconhecida' && (
        <Text style={styles.avisoConexao}>
          {/* 'erro' = o n8n não conseguiu consultar a Evolution (chave, rede):
              não dá pra afirmar que o WhatsApp caiu */}
          {status.conexao === 'erro'
            ? 'Não foi possível verificar a conexão do WhatsApp. O envio pode falhar; avise o gestor.'
            : 'WhatsApp da loja desconectado. Mensagens novas não chegam até reconectar.'}
        </Text>
      )}
      {erroLista && <Text style={styles.avisoConexao}>Não foi possível carregar: {erroLista}</Text>}

      <TextInput
        style={styles.busca}
        placeholder="Buscar por nome ou telefone"
        placeholderTextColor={colors.textMuted}
        value={busca}
        onChangeText={setBusca}
      />
      <View style={styles.filtros}>
        {filtros.map((f) => (
          <Pressable
            key={f.chave}
            style={[styles.filtro, filtro === f.chave && styles.filtroAtivo]}
            onPress={() => setFiltro(f.chave)}
          >
            <Text style={[styles.filtroTexto, filtro === f.chave && styles.filtroTextoAtivo]}>
              {f.rotulo}
              {f.total ? ` (${f.total})` : ''}
            </Text>
          </Pressable>
        ))}
      </View>

      {carregando ? (
        <ActivityIndicator style={styles.espera} />
      ) : (
        <FlatList
          data={visiveis}
          keyExtractor={(c) => c.id}
          onViewableItemsChanged={aoVerConversas}
          viewabilityConfig={VISIBILIDADE}
          ListEmptyComponent={
            <Text style={styles.vazio}>
              {busca.trim()
                ? 'Nenhuma conversa encontrada.'
                : filtro === 'esperando'
                  ? 'Nenhum cliente sem resposta.'
                  : filtro === 'fila'
                    ? 'Nenhum cliente esperando atendimento.'
                    : 'Nenhuma conversa aqui.'}
            </Text>
          }
          renderItem={({ item: c }) => (
            <Pressable style={[styles.item, c.id === abertaId && styles.itemAberto]} onPress={() => abrir(c)}>
              <AvatarConversa conversaId={c.id} nome={nomeConversa(c)} />
              <View style={styles.itemInfo}>
                <View style={styles.linha}>
                  <Text style={styles.itemNome} numberOfLines={1}>
                    {nomeConversa(c)}
                  </Text>
                  {c.ultimaMsgEm && (
                    <Text style={styles.itemHora}>
                      {rotuloDia(c.ultimaMsgEm) === 'Hoje' ? hora(c.ultimaMsgEm) : rotuloDia(c.ultimaMsgEm)}
                    </Text>
                  )}
                </View>
                <View style={styles.linha}>
                  <Text style={[styles.itemTexto, c.naoLidas > 0 && styles.itemTextoNaoLido]} numberOfLines={1}>
                    {c.ultimaMsgDirecao === 'enviada' ? 'Loja: ' : ''}
                    {c.ultimaMsgTexto}
                  </Text>
                  {c.naoLidas > 0 && (
                    <View style={styles.contador}>
                      <Text style={styles.contadorTexto}>{c.naoLidas}</Text>
                    </View>
                  )}
                </View>
                {esperando(c) && (
                  <Text style={[styles.itemEspera, c.atrasada && styles.itemEsperaAtrasada]} numberOfLines={1}>
                    {c.atrasada ? '⏰ ' : ''}Sem resposta há {c.esperaMin ?? 0} min
                  </Text>
                )}
                {(c.nomeResponsavel || c.situacao === 'resolvida' || c.naoAtendimento) && (
                  <Text style={styles.itemEtiqueta} numberOfLines={1}>
                    {c.naoAtendimento
                      ? 'Não é atendimento'
                      : c.situacao === 'resolvida'
                        ? '✓ Resolvida'
                        : `Com ${nomeCurto(c.nomeResponsavel!)}`}
                  </Text>
                )}
              </View>
            </Pressable>
          )}
        />
      )}
    </View>
  );

  const conversa = aberta ? (
    <Conversa
      key={aberta.id}
      conversa={aberta}
      versao={versao}
      ativa={focado}
      minha={minha(aberta)}
      painelAoLado={painelAoLado}
      respostas={respostas}
      aoMudarRespostas={carregarRespostas}
      aoVoltar={duasColunas ? null : () => setAbertaId(null)}
      aoMudar={() => atualizarConversas([aberta.id], [])}
    />
  ) : null;

  if (!duasColunas) return <View style={styles.tela}>{conversa ?? lista}</View>;
  return (
    <View style={[styles.tela, styles.telaDupla]}>
      {lista}
      <View style={styles.colunaConversa}>
        {conversa ?? <Text style={styles.semConversa}>Escolha uma conversa na lista.</Text>}
      </View>
    </View>
  );
}

interface ConversaProps {
  conversa: ConversaChat;
  versao: number;
  ativa: boolean;
  minha: boolean;
  painelAoLado: boolean;
  respostas: RespostaRapida[];
  aoMudarRespostas: () => Promise<void>;
  aoVoltar: (() => void) | null;
  aoMudar: () => Promise<void>;
}

function Conversa({
  conversa,
  versao,
  ativa,
  minha,
  painelAoLado,
  respostas,
  aoMudarRespostas,
  aoVoltar,
  aoMudar,
}: ConversaProps) {
  const { profile } = useAuth();
  const [mensagens, setMensagens] = useState<MensagemChat[] | null>(null);
  const [erro, setErro] = useState<string | null>(null);
  const [limite, setLimite] = useState(PAGINA_MENSAGENS);
  const [texto, setTexto] = useState('');
  const [enviando, setEnviando] = useState(false);
  const [executando, setExecutando] = useState(false);
  const [vinculando, setVinculando] = useState(false);
  const [fichaAberta, setFichaAberta] = useState(false);
  const [gravando, setGravando] = useState(false);
  const [anexando, setAnexando] = useState(false);
  const [arquivo, setArquivo] = useState<ArquivoEscolhido | null>(null);
  const campo = useRef<TextInput>(null);
  // Cursor no campo; null = no fim. Digitar zera (o aviso de seleção pode
  // chegar antes da mudança de texto e ficar velho).
  const [cursor, setCursor] = useState<number | null>(null);
  // Esc fecha a lista do "/" até o texto mudar de novo.
  const [ocultoPara, setOcultoPara] = useState<string | null>(null);
  const [selecionada, setSelecionada] = useState(0);
  const [gerenciando, setGerenciando] = useState(false);
  const acessoRegistrado = useRef(false);
  const montada = useRef(true);
  const enfileirar = usarFila();

  useEffect(() => {
    montada.current = true;
    return () => {
      montada.current = false;
    };
  }, []);

  const recarregar = useCallback(
    () =>
      enfileirar(async () => {
        try {
          const lista = await repository.getMensagensChat(conversa.id, limite);
          if (!montada.current) return;
          setMensagens((antigas) => reaproveitar(antigas ?? SEM_MENSAGENS, lista));
          setErro(null);
        } catch (e) {
          if (montada.current) setErro(mensagemErro(e));
        }
      }),
    [conversa.id, limite, enfileirar]
  );

  useEffect(() => {
    if (ativa) recarregar();
  }, [recarregar, versao, ativa]);

  // Tempo real: busca só as mensagens desta conversa que mudaram.
  const aoMudarMensagens = usarEstavel((mudancas: MudancaChat[]) => {
    const ids = new Set<string>();
    const removidas = new Set<string>();
    for (const m of mudancas) {
      if (m.tipo !== 'mensagem') continue;
      if (m.removida) removidas.add(m.id);
      else if (m.conversaId === conversa.id) ids.add(m.id);
    }
    removidas.forEach((id) => ids.delete(id));
    if (ids.size + removidas.size === 0) return;
    enfileirar(async () => {
      try {
        const alteradas = ids.size > 0 ? await repository.getMensagensChatPorId(conversa.id, [...ids]) : [];
        if (!montada.current) return;
        setMensagens((antigas) => antigas && aplicar(antigas, alteradas, [...removidas], porAntigas));
      } catch {
        // a recarga de 30 s cobre
      }
    });
  });
  useEffect(() => {
    if (!ativa) return;
    return ouvirChat(aoMudarMensagens);
  }, [ativa, aoMudarMensagens]);

  // Um pedido só com os links de todos os arquivos da conversa.
  useEffect(() => {
    const paths = (mensagens ?? SEM_MENSAGENS).flatMap((m) => (m.midiaStatus === 'pronta' && m.midiaPath ? [m.midiaPath] : []));
    if (paths.length > 0) preCarregarUrls(paths);
  }, [mensagens]);

  // Envios locais (voz/foto/PDF): o balão sai quando a mensagem do banco,
  // com o mesmo arquivo, aparece.
  const todosEnvios = useEnviosLocais();
  const noBanco = useMemo(() => new Set((mensagens ?? SEM_MENSAGENS).map((m) => m.midiaPath)), [mensagens]);
  const locais = useMemo(
    () => todosEnvios.filter((e) => e.conversaId === conversa.id && !(e.path && noBanco.has(e.path))),
    [todosEnvios, noBanco, conversa.id]
  );
  useEffect(() => {
    removerEnvios(
      todosEnvios
        .filter((e) => e.conversaId === conversa.id && e.path && noBanco.has(e.path))
        .map((e) => e.mensagem.id)
    );
  }, [todosEnvios, noBanco, conversa.id]);
  // já subiu: se o tempo real não avisar, busca
  const aguardando = locais.some((e) => e.mensagem.status === 'pendente');
  useEffect(() => {
    if (aguardando) {
      recarregar();
      aoMudar();
    }
  }, [aguardando]);

  // Abrir = lida + registro de acesso (uma vez); com a conversa aberta,
  // cada mensagem nova também já conta como lida.
  useEffect(() => {
    if (!ativa) return;
    if (acessoRegistrado.current && conversa.naoLidas === 0) return;
    const registrar = !acessoRegistrado.current;
    acessoRegistrado.current = true;
    const tinhaNaoLida = conversa.naoLidas > 0;
    repository
      .marcarLidaChat(conversa.id, registrar)
      .then(() => {
        // contador some na hora, sem depender do tempo real
        if (tinhaNaoLida) aoMudar();
      })
      .catch(() => {
        if (registrar) acessoRegistrado.current = false;
      });
  }, [conversa.id, conversa.naoLidas, ativa]);

  const executar = async (titulo: string, acao: () => Promise<void>) => {
    setExecutando(true);
    try {
      await acao();
      await Promise.all([aoMudar(), recarregar()]);
    } catch (e) {
      alertar(titulo, mensagemErro(e));
    } finally {
      setExecutando(false);
    }
  };

  // ---------- respostas rápidas ("/") ----------
  const comando = conversa.podeResponder && !gravando ? comandoNoCursor(texto, cursor ?? texto.length) : null;
  const sugestoes = useMemo(() => (comando ? filtrarRespostas(respostas, comando.termo) : []), [comando?.termo, respostas]);
  const listaAberta = comando != null && ocultoPara !== texto;
  useEffect(() => setSelecionada(0), [comando?.termo]);

  const mudarTexto = (novo: string) => {
    setTexto(novo);
    setCursor(null);
  };

  const escolherResposta = (r: RespostaRapida) => {
    if (!comando) return;
    const pronta = preencherResposta(r.texto, {
      cliente: primeiroNome(conversa.nomeCliente) ?? primeiroNome(conversa.nomeWhatsapp),
      vendedor: primeiroNome(profile?.nome),
    });
    mudarTexto(inserirResposta(texto, comando, pronta));
    campo.current?.focus();
  };

  // Botão ⚡ (no celular "/" dá mais trabalho): abre a mesma lista.
  const abrirRespostas = () => {
    if (!comando) mudarTexto(texto + (texto && !/\s$/.test(texto) ? ' ' : '') + '/');
    setOcultoPara(null);
    campo.current?.focus();
  };

  const enviar = async () => {
    const limpo = texto.trim();
    if (!limpo || enviando) return;
    // "/ob" sozinho nunca vai pro cliente: vira o texto, para conferir
    const exata = comando && sugestoes.find((r) => r.atalho === comando.termo);
    if (exata && limpo === `/${exata.atalho}`) {
      escolherResposta(exata);
      return;
    }
    setEnviando(true);
    try {
      await repository.enviarTextoChat(conversa.id, limpo);
      setTexto('');
      await Promise.all([aoMudar(), recarregar()]);
    } catch (e) {
      // o texto fica no campo: ninguém perde o que digitou
      alertar('Mensagem não enviada', mensagemErro(e));
    } finally {
      setEnviando(false);
    }
  };

  const escolher = async (escolha: () => Promise<ArquivoEscolhido | null>) => {
    setAnexando(false);
    try {
      setArquivo(await escolha());
    } catch (e) {
      alertar('Não foi possível anexar', mensagemErro(e));
    }
  };

  const reenviar = usarEstavel((m: MensagemChat) => {
    if (ehEnvioLocal(m.id)) {
      tentarEnvioDeNovo(m.id);
      return;
    }
    confirmar(
      'Tentar de novo?',
      m.erro ?? 'A mensagem não foi enviada.',
      () => executar('Não foi possível reenviar', () => repository.reenviarMensagemChat(m.id)),
      { textoConfirmar: 'Reenviar' }
    );
  });

  const baixarDeNovo = usarEstavel((m: MensagemChat) => {
    executar('Não foi possível carregar', () => repository.baixarMidiaDeNovoChat(m.id));
  });

  const descartar = usarEstavel((m: MensagemChat) => removerEnvios([m.id]));

  const resolver = () =>
    confirmar(
      'Resolver conversa',
      'Ela sai da sua lista. Se o cliente escrever de novo, volta para quem estava com ela (se estiver em atendimento).',
      () =>
        executar('Não foi possível resolver', async () => {
          await repository.resolverConversaChat(conversa.id);
          aoVoltar?.();
        }),
      { textoConfirmar: 'Resolver' }
    );

  const marcarAtendimento = () => {
    const marcar = () =>
      executar('Não foi possível marcar', () =>
        repository.marcarAtendimentoChat(conversa.id, conversa.naoAtendimento)
      );
    if (conversa.naoAtendimento) {
      marcar();
      return;
    }
    confirmar(
      'Não é atendimento?',
      'Para contato pessoal, fornecedor etc. Esta conversa deixa de gerar alerta e fica fora da performance.',
      marcar,
      { textoConfirmar: 'Marcar' }
    );
  };

  // Enter envia e Shift+Enter quebra linha, só no navegador. Com a lista
  // do "/" aberta: setas escolhem, Enter/Tab inserem, Esc fecha.
  const aoTeclar = (e: any) => {
    if (Platform.OS !== 'web' || e.nativeEvent.isComposing) return; // acento/ideograma em composição
    const tecla = e.nativeEvent.key;
    if (listaAberta && tecla === 'Escape') {
      e.preventDefault();
      setOcultoPara(texto);
      return;
    }
    if (listaAberta && sugestoes.length > 0) {
      if (tecla === 'ArrowDown' || tecla === 'ArrowUp') {
        e.preventDefault();
        const passo = tecla === 'ArrowDown' ? 1 : -1;
        setSelecionada((s) => (s + passo + sugestoes.length) % sugestoes.length);
        return;
      }
      if ((tecla === 'Enter' && !e.nativeEvent.shiftKey) || tecla === 'Tab') {
        e.preventDefault();
        escolherResposta(sugestoes[Math.min(selecionada, sugestoes.length - 1)]);
        return;
      }
    }
    if (tecla !== 'Enter' || e.nativeEvent.shiftKey) return;
    e.preventDefault();
    enviar();
  };

  // FlatList invertida: abre no fim da conversa e não pula ao carregar antigas.
  const invertidas = useMemo(
    () => [...(mensagens ?? SEM_MENSAGENS), ...locais.map((e) => e.mensagem)].reverse(),
    [mensagens, locais]
  );
  const temMais = mensagens != null && mensagens.length >= limite;

  // Sem cadastro, ou com o painel já ao lado: o toque no nome vincula.
  const comFicha = !painelAoLado && conversa.codigoCliente != null;
  const painel = (
    <PainelCliente
      codigoCliente={conversa.codigoCliente}
      nomeCliente={conversa.nomeCliente}
      aoTrocarCadastro={() => {
        setFichaAberta(false);
        setVinculando(true);
      }}
    />
  );

  const corpo = (
    <KeyboardAvoidingView style={styles.flex} behavior={Platform.OS === 'ios' ? 'padding' : 'height'}>
      <View style={styles.cabecalho}>
        {aoVoltar && (
          <Pressable onPress={aoVoltar} hitSlop={10} accessibilityLabel="Voltar para a lista">
            <Ionicons name="arrow-back" size={24} color={colors.navy} />
          </Pressable>
        )}
        <AvatarConversa conversaId={conversa.id} nome={nomeConversa(conversa)} tamanho={38} pedir />
        <Pressable style={styles.flex} onPress={() => (comFicha ? setFichaAberta(true) : setVinculando(true))}>
          <Text style={styles.cabecalhoNome} numberOfLines={1}>
            {nomeConversa(conversa)}
          </Text>
          <Text style={styles.cabecalhoDetalhe} numberOfLines={1}>
            {formatarTelefone(conversa.telefone)}
            {conversa.codigoCliente == null
              ? ' · toque para vincular ao cadastro'
              : comFicha
                ? ' · toque para ver as compras'
                : ` · cliente ${conversa.codigoCliente}`}
          </Text>
        </Pressable>
        {comFicha && (
          <Pressable onPress={() => setFichaAberta(true)} hitSlop={10} accessibilityLabel="Ficha do cliente">
            <Ionicons name="person-circle-outline" size={28} color={colors.navy} />
          </Pressable>
        )}
      </View>

      <View style={styles.acoes}>
        <Text style={styles.acoesTexto} numberOfLines={1}>
          {conversa.situacao === 'resolvida'
            ? 'Resolvida'
            : minha
              ? 'Com você'
              : conversa.nomeResponsavel
                ? `Com ${nomeCurto(conversa.nomeResponsavel)}`
                : 'Na fila'}
        </Text>
        {executando && <ActivityIndicator size="small" />}
        {!minha && (
          <Botao
            rotulo="Assumir"
            desabilitado={executando}
            aoTocar={() => executar('Não foi possível assumir', () => repository.assumirConversaChat(conversa.id))}
          />
        )}
        {conversa.responsavelId != null && (
          <Botao
            rotulo="Passar adiante"
            desabilitado={executando}
            aoTocar={() => executar('Não foi possível passar adiante', () => repository.liberarConversaChat(conversa.id))}
          />
        )}
        <Botao
          rotulo={conversa.naoAtendimento ? 'É atendimento' : 'Não é atendimento'}
          desabilitado={executando}
          aoTocar={marcarAtendimento}
        />
        {conversa.situacao === 'aberta' && <Botao rotulo="Resolver" desabilitado={executando} aoTocar={resolver} />}
      </View>

      {erro && <Text style={styles.avisoConexao}>Não foi possível carregar as mensagens: {erro}</Text>}
      {mensagens == null ? (
        <View style={styles.flex}>{!erro && <ActivityIndicator style={styles.espera} />}</View>
      ) : (
        <FlatList
          style={styles.mensagens}
          contentContainerStyle={styles.mensagensConteudo}
          inverted
          data={invertidas}
          keyExtractor={chaveMensagem}
          keyboardShouldPersistTaps="handled"
          ListFooterComponent={
            temMais ? (
              <Pressable style={styles.verMais} onPress={() => setLimite((l) => l + PAGINA_MENSAGENS)}>
                <Text style={styles.verMaisTexto}>Ver mensagens anteriores</Text>
              </Pressable>
            ) : null
          }
          renderItem={({ item: m, index }) => {
            const anterior = invertidas[index + 1];
            const mudouDia = !anterior || rotuloDia(anterior.criadoEm) !== rotuloDia(m.criadoEm);
            return (
              <View>
                {mudouDia && <Text style={styles.dia}>{rotuloDia(m.criadoEm)}</Text>}
                <Balao
                  mensagem={m}
                  podeReenviar={conversa.podeResponder}
                  aoReenviar={reenviar}
                  aoBaixarDeNovo={baixarDeNovo}
                  aoDescartar={descartar}
                />
              </View>
            );
          }}
        />
      )}

      {conversa.podeResponder && anexando && !gravando && (
        <View style={styles.anexos}>
          {Platform.OS !== 'web' && (
            <Anexo icone="camera" rotulo="Câmera" aoTocar={() => escolher(() => escolherFoto('camera'))} />
          )}
          <Anexo icone="image" rotulo="Foto" aoTocar={() => escolher(() => escolherFoto('galeria'))} />
          {suportaDocumento() && <Anexo icone="document-text" rotulo="PDF" aoTocar={() => escolher(escolherPdf)} />}
        </View>
      )}

      {listaAberta && comando && (
        <SugestoesRespostas
          sugestoes={sugestoes}
          selecionada={selecionada}
          termo={comando.termo}
          semNenhuma={respostas.length === 0}
          aoEscolher={escolherResposta}
          aoGerenciar={() => setGerenciando(true)}
        />
      )}

      {conversa.podeResponder && gravando ? (
        <GravadorAudio
          ativa={ativa}
          aoFechar={() => setGravando(false)}
          aoEnviar={(audio) => enviarMidia(conversa.id, audio)}
        />
      ) : conversa.podeResponder ? (
        <View style={styles.escrever}>
          <Pressable
            style={styles.anexar}
            onPress={() => setAnexando((a) => !a)}
            accessibilityLabel="Anexar foto ou PDF"
          >
            <Ionicons name={anexando ? 'close' : 'attach'} size={24} color={colors.navy} />
          </Pressable>
          <Pressable style={styles.anexar} onPress={abrirRespostas} accessibilityLabel="Respostas rápidas">
            <Ionicons name="flash-outline" size={22} color={colors.navy} />
          </Pressable>
          <TextInput
            ref={campo}
            style={styles.campo}
            placeholder="Escreva ou digite / para respostas"
            placeholderTextColor={colors.textMuted}
            value={texto}
            onChangeText={mudarTexto}
            onSelectionChange={(e) => setCursor(e.nativeEvent.selection.end)}
            onKeyPress={aoTeclar}
            multiline
            maxLength={4000}
          />
          {!texto.trim() && !enviando && suportaGravar() ? (
            <Pressable style={styles.enviar} onPress={() => setGravando(true)} accessibilityLabel="Gravar áudio">
              <Ionicons name="mic" size={22} color={colors.white} />
            </Pressable>
          ) : (
            <Pressable
              style={[styles.enviar, (!texto.trim() || enviando) && styles.desabilitado]}
              onPress={enviar}
              disabled={!texto.trim() || enviando}
              accessibilityLabel="Enviar mensagem"
            >
              {enviando ? (
                <ActivityIndicator color={colors.white} size="small" />
              ) : (
                <Ionicons name="send" size={20} color={colors.white} />
              )}
            </Pressable>
          )}
        </View>
      ) : (
        <Text style={styles.bloqueado}>
          Prazo de resposta encerrado. Aguardando um novo contato do cliente.
        </Text>
      )}

      {arquivo && (
        <PreviaArquivo
          arquivo={arquivo}
          destinatario={nomeConversa(conversa)}
          aoFechar={() => setArquivo(null)}
          aoEnviar={(legenda) => enviarMidia(conversa.id, { ...arquivo, texto: legenda })}
        />
      )}

      {gerenciando && (
        <GerenciarRespostas
          respostas={respostas}
          ehGestor={profile?.role === 'gestor'}
          aoFechar={() => {
            setGerenciando(false);
            campo.current?.focus();
          }}
          aoMudar={aoMudarRespostas}
        />
      )}

      {vinculando && (
        <VincularCliente
          conversa={conversa}
          aoFechar={() => setVinculando(false)}
          aoVincular={(codigo) => {
            setVinculando(false);
            executar('Não foi possível vincular', () => repository.vincularClienteChat(conversa.id, codigo));
          }}
        />
      )}

      {fichaAberta && comFicha && (
        <Modal visible animationType="slide" onRequestClose={() => setFichaAberta(false)}>
          <View style={styles.ficha}>
            <View style={styles.fichaCabecalho}>
              <Pressable onPress={() => setFichaAberta(false)} hitSlop={10} accessibilityLabel="Voltar para a conversa">
                <Ionicons name="arrow-back" size={24} color={colors.navy} />
              </Pressable>
              <Text style={styles.cabecalhoNome}>Ficha do cliente</Text>
            </View>
            {painel}
          </View>
        </Modal>
      )}
    </KeyboardAvoidingView>
  );

  if (!painelAoLado) return corpo;
  return (
    <View style={[styles.flex, styles.comPainel]}>
      {corpo}
      <View style={styles.colunaPainel}>{painel}</View>
    </View>
  );
}

function Botao({ rotulo, aoTocar, desabilitado }: { rotulo: string; aoTocar: () => void; desabilitado: boolean }) {
  return (
    <Pressable style={[styles.botao, desabilitado && styles.desabilitado]} onPress={aoTocar} disabled={desabilitado}>
      <Text style={styles.botaoTexto}>{rotulo}</Text>
    </Pressable>
  );
}

function Anexo({ icone, rotulo, aoTocar }: { icone: 'camera' | 'image' | 'document-text'; rotulo: string; aoTocar: () => void }) {
  return (
    <Pressable style={styles.anexo} onPress={aoTocar}>
      <Ionicons name={icone} size={20} color={colors.navy} />
      <Text style={styles.botaoTexto}>{rotulo}</Text>
    </Pressable>
  );
}

interface BalaoProps {
  mensagem: MensagemChat;
  podeReenviar: boolean;
  aoReenviar: (m: MensagemChat) => void;
  aoBaixarDeNovo: (m: MensagemChat) => void;
  aoDescartar: (m: MensagemChat) => void;
}

const Balao = React.memo(function Balao({ mensagem: m, podeReenviar, aoReenviar, aoBaixarDeNovo, aoDescartar }: BalaoProps) {
  const enviada = m.direcao === 'enviada';
  const falhou = m.status === 'falhou';
  return (
    <View style={[styles.balao, enviada ? styles.balaoEnviado : styles.balaoRecebido, falhou && styles.balaoFalhou]}>
      {enviada && m.nomeAutor && <Text style={styles.balaoAutor}>{nomeCurto(m.nomeAutor)}</Text>}
      {m.tipo !== 'texto' &&
        (ROTULO_SEM_ARQUIVO[m.tipo] ? (
          <Text style={styles.balaoMidia}>{ROTULO_SEM_ARQUIVO[m.tipo]} · veja no celular da loja</Text>
        ) : (
          <MidiaBalao mensagem={m} aoBaixarDeNovo={() => aoBaixarDeNovo(m)} />
        ))}
      {/* documento sem legenda chega com o nome do arquivo no texto */}
      {!!m.texto && !(m.tipo === 'documento' && m.midiaStatus === 'pronta' && (!m.midiaNome || m.texto === m.midiaNome)) && (
        <Text style={styles.balaoTexto} selectable>
          {m.texto}
        </Text>
      )}
      <View style={styles.balaoRodape}>
        <Text style={styles.balaoHora}>{hora(m.criadoEm)}</Text>
        {enviada && <IconeStatus status={m.status} />}
      </View>
      {falhou && (
        <>
          <Text style={styles.balaoErro}>{m.erro ?? 'Falha ao enviar.'}</Text>
          <View style={styles.linha}>
            {podeReenviar && (
              <Pressable onPress={() => aoReenviar(m)} hitSlop={6}>
                <Text style={styles.reenviar}>Tentar de novo</Text>
              </Pressable>
            )}
            {ehEnvioLocal(m.id) && (
              <Pressable onPress={() => aoDescartar(m)} hitSlop={6}>
                <Text style={styles.reenviar}>Descartar</Text>
              </Pressable>
            )}
          </View>
        </>
      )}
    </View>
  );
});

function IconeStatus({ status }: { status: MensagemChat['status'] }) {
  if (status === 'pendente' || status === 'enviando') {
    return <Ionicons name="time-outline" size={14} color={colors.textMuted} accessibilityLabel="Enviando" />;
  }
  if (status === 'falhou') {
    return <Ionicons name="alert-circle" size={14} color={colors.red} accessibilityLabel="Falhou" />;
  }
  if (status === 'enviada') {
    return <Ionicons name="checkmark" size={14} color={colors.textMuted} accessibilityLabel="Enviada" />;
  }
  const lida = status === 'lida';
  return (
    <Ionicons
      name="checkmark-done"
      size={14}
      color={lida ? '#2563EB' : colors.textMuted}
      accessibilityLabel={lida ? 'Lida' : 'Entregue'}
    />
  );
}

interface VincularClienteProps {
  conversa: ConversaChat;
  aoFechar: () => void;
  aoVincular: (codigoCliente: number | null) => void;
}

function VincularCliente({ conversa, aoFechar, aoVincular }: VincularClienteProps) {
  const [termo, setTermo] = useState('');
  const [resultados, setResultados] = useState<ClienteBusca[]>([]);
  const [buscando, setBuscando] = useState(false);

  const termoLimpo = termo.trim();
  useEffect(() => {
    if (termoLimpo.length < 2) {
      setResultados([]);
      setBuscando(false);
      return;
    }
    let vivo = true;
    setBuscando(true);
    const timer = setTimeout(async () => {
      try {
        const lista = await repository.buscarClientesParaCarteira(termoLimpo);
        if (vivo) setResultados(lista.slice(0, 8));
      } catch {
        if (vivo) setResultados([]);
      } finally {
        if (vivo) setBuscando(false);
      }
    }, 350);
    return () => {
      vivo = false;
      clearTimeout(timer);
    };
  }, [termoLimpo]);

  return (
    <Modal visible transparent animationType="fade" onRequestClose={aoFechar}>
      <Pressable style={styles.modalFundo} onPress={aoFechar}>
        <Pressable style={styles.modal} onPress={() => {}}>
          <Text style={styles.modalTitulo}>Vincular ao cadastro</Text>
          <Text style={styles.modalDetalhe}>
            {formatarTelefone(conversa.telefone)}
            {conversa.nomeWhatsapp ? ` · no WhatsApp: ${conversa.nomeWhatsapp}` : ''}
          </Text>
          {conversa.codigoCliente != null && (
            <View style={styles.linha}>
              <Text style={[styles.resultadoNome, styles.flex]} numberOfLines={1}>
                Vinculado a {conversa.nomeCliente ?? conversa.codigoCliente}
              </Text>
              <Pressable onPress={() => aoVincular(null)} hitSlop={6}>
                <Text style={styles.reenviar}>Desvincular</Text>
              </Pressable>
            </View>
          )}
          <TextInput
            style={styles.busca}
            placeholder="Nome, CPF ou código do cliente"
            placeholderTextColor={colors.textMuted}
            value={termo}
            onChangeText={setTermo}
            autoFocus
          />
          {buscando && <ActivityIndicator />}
          {!buscando && termoLimpo.length >= 2 && resultados.length === 0 && (
            <Text style={styles.modalDetalhe}>Nenhum cliente encontrado.</Text>
          )}
          {resultados.map((c) => (
            <Pressable key={c.codigo} style={styles.resultado} onPress={() => aoVincular(c.codigo)}>
              <Text style={styles.resultadoNome} numberOfLines={1}>
                {c.nome}
              </Text>
              <Text style={styles.modalDetalhe}>
                {c.codigo}
                {c.telefone ? ` · ${c.telefone}` : ''}
              </Text>
            </Pressable>
          ))}
          <Pressable style={styles.modalFechar} onPress={aoFechar}>
            <Text style={styles.botaoTexto}>Fechar</Text>
          </Pressable>
        </Pressable>
      </Pressable>
    </Modal>
  );
}

const styles = StyleSheet.create({
  flex: { flex: 1 },
  tela: { flex: 1, backgroundColor: colors.background },
  telaDupla: { flexDirection: 'row' },
  colunaLista: { flex: 1, paddingHorizontal: 12, paddingTop: 12 },
  colunaListaFixa: {
    // não usar "flex: 0": na web vira base 0% e a coluna some
    flexGrow: 0,
    flexShrink: 0,
    flexBasis: 340,
    borderRightWidth: 1,
    borderRightColor: colors.border,
    backgroundColor: colors.white,
  },
  colunaConversa: { flex: 1 },
  comPainel: { flexDirection: 'row' },
  colunaPainel: {
    flexGrow: 0,
    flexShrink: 0,
    flexBasis: 320,
    borderLeftWidth: 1,
    borderLeftColor: colors.border,
    backgroundColor: colors.white,
  },
  ficha: { flex: 1, backgroundColor: colors.white, paddingTop: Platform.OS === 'android' ? 8 : 0 },
  fichaCabecalho: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 12,
    paddingHorizontal: 14,
    paddingVertical: 12,
    borderBottomWidth: 1,
    borderBottomColor: colors.border,
  },
  semConversa: { color: colors.textSecondary, textAlign: 'center', marginTop: 80 },
  titulo: { fontSize: 18, fontWeight: '700', color: colors.textPrimary, marginBottom: 10 },
  plantao: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 10,
    padding: 10,
    borderRadius: 8,
    borderWidth: 1,
    borderColor: colors.border,
    backgroundColor: colors.white,
    marginBottom: 10,
  },
  plantaoTexto: { fontSize: 13, fontWeight: '700', color: colors.textPrimary },
  plantaoDetalhe: { fontSize: 11, color: colors.textSecondary, marginTop: 1 },
  espera: { marginTop: 24 },
  vazio: { color: colors.textSecondary, textAlign: 'center', marginTop: 32 },
  avisoConexao: {
    backgroundColor: '#FEF2F2',
    color: '#991B1B',
    fontSize: 13,
    padding: 10,
    borderRadius: 8,
    marginBottom: 10,
  },
  busca: {
    backgroundColor: colors.background,
    borderRadius: 8,
    borderWidth: 1,
    borderColor: colors.border,
    paddingHorizontal: 12,
    paddingVertical: 9,
    fontSize: 14,
    color: colors.textPrimary,
  },
  filtros: { flexDirection: 'row', flexWrap: 'wrap', gap: 8, marginVertical: 10 },
  filtro: {
    paddingHorizontal: 12,
    paddingVertical: 7,
    borderRadius: 999,
    borderWidth: 1,
    borderColor: colors.border,
    backgroundColor: colors.white,
  },
  filtroAtivo: { backgroundColor: colors.navy, borderColor: colors.navy },
  filtroTexto: { fontSize: 13, fontWeight: '600', color: colors.textSecondary },
  filtroTextoAtivo: { color: colors.white },
  linha: { flexDirection: 'row', alignItems: 'center', gap: 8 },
  item: {
    flexDirection: 'row',
    gap: 10,
    paddingVertical: 11,
    paddingHorizontal: 6,
    borderBottomWidth: StyleSheet.hairlineWidth,
    borderBottomColor: colors.border,
    borderRadius: 8,
  },
  itemAberto: { backgroundColor: '#E8EEF6' },
  itemInfo: { flex: 1, minWidth: 0 },
  itemNome: { flex: 1, fontSize: 15, fontWeight: '700', color: colors.textPrimary },
  itemHora: { fontSize: 11, color: colors.textSecondary },
  itemTexto: { flex: 1, fontSize: 13, color: colors.textSecondary, marginTop: 2 },
  itemTextoNaoLido: { color: colors.textPrimary, fontWeight: '600' },
  itemEspera: { fontSize: 12, fontWeight: '600', color: '#92400E', marginTop: 3 },
  itemEsperaAtrasada: { color: '#B91C1C', fontWeight: '700' },
  itemEtiqueta: { fontSize: 11, color: colors.textSecondary, marginTop: 3 },
  contador: {
    minWidth: 20,
    height: 20,
    borderRadius: 10,
    paddingHorizontal: 6,
    backgroundColor: colors.success,
    alignItems: 'center',
    justifyContent: 'center',
  },
  contadorTexto: { color: colors.white, fontSize: 11, fontWeight: '700' },
  cabecalho: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 12,
    paddingHorizontal: 14,
    paddingVertical: 10,
    backgroundColor: colors.white,
  },
  cabecalhoNome: { fontSize: 16, fontWeight: '700', color: colors.textPrimary },
  cabecalhoDetalhe: { fontSize: 12, color: colors.textSecondary, marginTop: 1 },
  acoes: {
    flexDirection: 'row',
    flexWrap: 'wrap',
    alignItems: 'center',
    gap: 8,
    paddingHorizontal: 14,
    paddingBottom: 10,
    backgroundColor: colors.white,
    borderBottomWidth: 1,
    borderBottomColor: colors.border,
  },
  acoesTexto: { flexGrow: 1, fontSize: 12, fontWeight: '600', color: colors.textSecondary },
  botao: { borderWidth: 1, borderColor: colors.navy, borderRadius: 8, paddingHorizontal: 10, paddingVertical: 6 },
  botaoTexto: { color: colors.navy, fontWeight: '700', fontSize: 12 },
  desabilitado: { opacity: 0.45 },
  mensagens: { flex: 1 },
  mensagensConteudo: { padding: 12 },
  verMais: { alignSelf: 'center', padding: 10 },
  verMaisTexto: { color: colors.navy, fontWeight: '600', fontSize: 13 },
  dia: {
    alignSelf: 'center',
    fontSize: 11,
    color: colors.textSecondary,
    backgroundColor: colors.border,
    paddingHorizontal: 10,
    paddingVertical: 3,
    borderRadius: 10,
    overflow: 'hidden',
    marginVertical: 10,
  },
  balao: { maxWidth: '80%', borderRadius: 12, paddingHorizontal: 12, paddingVertical: 8, marginBottom: 6 },
  balaoRecebido: { alignSelf: 'flex-start', backgroundColor: colors.white, borderWidth: 1, borderColor: colors.border },
  balaoEnviado: { alignSelf: 'flex-end', backgroundColor: '#DCF1E4' },
  balaoFalhou: { backgroundColor: '#FEF2F2' },
  balaoAutor: { fontSize: 11, fontWeight: '700', color: colors.navyLight, marginBottom: 2 },
  balaoMidia: { fontSize: 13, fontStyle: 'italic', color: colors.textSecondary },
  balaoTexto: { fontSize: 15, lineHeight: 20, color: colors.textPrimary },
  balaoRodape: { flexDirection: 'row', alignSelf: 'flex-end', alignItems: 'center', gap: 4, marginTop: 2 },
  balaoHora: { fontSize: 10, color: colors.textSecondary },
  balaoErro: { fontSize: 12, color: '#991B1B', marginTop: 4 },
  reenviar: { color: colors.navy, fontWeight: '700', fontSize: 13, marginTop: 4 },
  anexos: {
    flexDirection: 'row',
    gap: 10,
    paddingHorizontal: 12,
    paddingTop: 10,
    backgroundColor: colors.white,
    borderTopWidth: 1,
    borderTopColor: colors.border,
  },
  anexo: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 6,
    borderRadius: 8,
    borderWidth: 1,
    borderColor: colors.border,
    paddingHorizontal: 12,
    paddingVertical: 9,
  },
  anexar: { width: 36, height: 42, alignItems: 'center', justifyContent: 'center' },
  escrever: {
    flexDirection: 'row',
    alignItems: 'flex-end',
    gap: 8,
    padding: 10,
    backgroundColor: colors.white,
    borderTopWidth: 1,
    borderTopColor: colors.border,
  },
  campo: {
    flex: 1,
    minHeight: 42,
    maxHeight: 120,
    backgroundColor: colors.background,
    borderRadius: 20,
    borderWidth: 1,
    borderColor: colors.border,
    paddingHorizontal: 14,
    paddingVertical: 10,
    fontSize: 15,
    color: colors.textPrimary,
  },
  enviar: {
    width: 42,
    height: 42,
    borderRadius: 21,
    backgroundColor: colors.success,
    alignItems: 'center',
    justifyContent: 'center',
  },
  bloqueado: {
    textAlign: 'center',
    fontSize: 13,
    color: colors.textSecondary,
    padding: 14,
    backgroundColor: colors.white,
    borderTopWidth: 1,
    borderTopColor: colors.border,
  },
  modalFundo: { flex: 1, backgroundColor: 'rgba(0,0,0,0.4)', alignItems: 'center', justifyContent: 'center', padding: 16 },
  modal: { width: '100%', maxWidth: 420, backgroundColor: colors.white, borderRadius: 14, padding: 16, gap: 10 },
  modalTitulo: { fontSize: 16, fontWeight: '700', color: colors.textPrimary },
  modalDetalhe: { fontSize: 12, color: colors.textSecondary },
  resultado: { paddingVertical: 8, borderBottomWidth: StyleSheet.hairlineWidth, borderBottomColor: colors.border },
  resultadoNome: { fontSize: 14, color: colors.textPrimary },
  modalFechar: { alignSelf: 'flex-end', padding: 8 },
});

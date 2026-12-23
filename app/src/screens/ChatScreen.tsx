import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  ActivityIndicator,
  Alert,
  Animated,
  BackHandler,
  Easing,
  FlatList,
  Modal,
  PanResponder,
  Platform,
  Pressable,
  ScrollView,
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
import { AvisoFalta } from '../components/AvisoFalta';
import { juntarFrase, pareceFalta, resumoAviso, temOpcao } from '../lib/faltaChat';
import { pedirFotos } from '../lib/fotosChat';
import { repository } from '../data';
import { colors } from '../theme/colors';
import { alertar, confirmar } from '../lib/alert';
import { limparCacheVencido } from '../lib/cacheImagens';
import { INTERVALO_RECARGA_MS, ouvirChat } from '../lib/chatNaoLidas';
import {
  chaveMensagem,
  ehEnvioLocal,
  enviarMidia,
  enviarTexto,
  envioNoBanco,
  removerEnvios,
  tentarEnvioDeNovo,
  useEnviosLocais,
} from '../lib/enviosChat';
import { aplicar, reaproveitar } from '../lib/mesclar';
import { suportaGravar } from '../lib/audioChat';
import { ArquivoEscolhido, escolherFoto, escolherPdf, preCarregarUrls, suportaDocumento } from '../lib/midiaChat';
import { nomeCurto } from '../lib/format';
import { comandoNoCursor, filtrarRespostas, inserirResposta, preencherResposta, primeiroNome } from '../lib/respostasRapidas';
import {
  AlternativasFalta,
  ClienteBusca,
  CobrancaChat,
  ConversaChat,
  MensagemChat,
  MudancaChat,
  PessoaEmAtendimento,
  PRAZO_MEXER_CHAT_MS,
  RespostaRapida,
  StatusChat,
} from '../types/domain';
import EvitarTeclado from '../components/EvitarTeclado';

// A partir daqui (PC do balcão) lista e conversa ficam lado a lado.
const LARGURA_DUAS_COLUNAS = 800;
// E a partir daqui o painel do cliente fica ao lado da conversa.
const LARGURA_TRES_COLUNAS = 1200;
const LARGURA_PAINEL = 320;
// Painel do cliente recolhido ou não: fica guardado no navegador, vale
// para todas as conversas e sobrevive a recarregar a página.
const CHAVE_PAINEL_RECOLHIDO = 'chat.painelRecolhido';

function lerPainelRecolhido(): boolean {
  try {
    return Platform.OS === 'web' && globalThis.localStorage?.getItem(CHAVE_PAINEL_RECOLHIDO) === '1';
  } catch {
    return false;
  }
}

function guardarPainelRecolhido(recolhido: boolean) {
  try {
    if (Platform.OS === 'web') globalThis.localStorage?.setItem(CHAVE_PAINEL_RECOLHIDO, recolhido ? '1' : '0');
  } catch {
    // modo privado/sem espaço: só não lembra
  }
}
const PAGINA_MENSAGENS = 50;
// conta como "na tela" com metade do item à vista
const VISIBILIDADE = { itemVisiblePercentThreshold: 50 };
const SEM_MENSAGENS: MensagemChat[] = [];

type Filtro = 'fila' | 'minhas' | 'todas';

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

// Um aviso por número fora do ar. Com um número só, o texto não cita rótulo.
// 'erro' = o n8n não conseguiu consultar a Evolution (chave, rede): não dá
// pra afirmar que o WhatsApp caiu.
function avisosConexao(s: StatusChat): string[] {
  const lista = s.numeros.length ? s.numeros : [{ rotulo: '', conexao: s.conexao }];
  const varios = lista.length > 1;
  return lista
    .filter((n) => n.conexao !== 'open' && n.conexao !== 'desconhecida')
    .map((n) => {
      const qual = varios ? `WhatsApp ${n.rotulo}` : 'WhatsApp da loja';
      return n.conexao === 'erro'
        ? `Não foi possível verificar a conexão do ${qual}. O envio pode falhar; avise o gestor.`
        : `${qual} desconectado. Mensagens novas não chegam até reconectar.`;
    });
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

// Mensagem citada (responder em cima de outra), no balão e na barra
// "Respondendo a". Cores como no WhatsApp: uma pra cada lado.
const ROTULO_CITADA: Record<MensagemChat['tipo'], string> = {
  texto: 'Mensagem',
  imagem: '📷 Foto',
  audio: '🎤 Áudio',
  video: '🎬 Vídeo',
  documento: '📄 Documento',
  figurinha: '🙂 Figurinha',
  localizacao: '📍 Localização',
  contato: '👤 Contato',
  outro: 'Mensagem',
};
const COR_CITADA = { recebida: '#7C3AED', enviada: '#15803D' } as const;

function textoCitada(tipo: MensagemChat['tipo'] | null, texto: string | null, apagada = false): string {
  if (apagada) return '🚫 Mensagem apagada';
  if (!tipo || tipo === 'texto') return texto || 'Mensagem';
  return texto ? `${ROTULO_CITADA[tipo]}: ${texto}` : ROTULO_CITADA[tipo];
}

function autorCitada(direcao: MensagemChat['direcao'] | null, autor: string | null, nomeCliente: string): string {
  if (direcao === 'recebida') return nomeCliente;
  if (!autor) return 'Farmácia';
  return autor === 'Celular da loja' ? autor : nomeCurto(autor);
}

// Editar/apagar: mesma regra do banco (chat_mensagem_mexivel), que é quem
// decide de verdade — aqui só esconde a opção que ele recusaria.
function podeMexer(m: MensagemChat): boolean {
  return (
    m.direcao === 'enviada' &&
    !ehEnvioLocal(m.id) &&
    m.apagadaEm == null &&
    m.acaoStatus !== 'pendente' &&
    m.acaoStatus !== 'enviando' &&
    Date.now() - Date.parse(m.criadoEm) < PRAZO_MEXER_CHAT_MS
  );
}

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
  const [painelRecolhido, setPainelRecolhido] = useState(lerPainelRecolhido);
  const alternarPainel = useCallback(() => {
    setPainelRecolhido((r) => {
      guardarPainelRecolhido(!r);
      return !r;
    });
  }, []);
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
  // hoje o banco desligou por inatividade (aviso abaixo do botão)
  const [desligado, setDesligado] = useState<{ em: string; minutos: number | null } | null>(null);
  // explicação do botão só ao tocar no "i": o cartão fixo tomava a lista no celular (23/12/2026)
  const [verAjudaPlantao, setVerAjudaPlantao] = useState(false);
  const gravandoPlantao = useRef(false);
  // Relê junto com a lista: o banco desliga quem passa 30 min sem
  // responder com cliente chegando e colega ativo (migracao_chat_transferir.sql).
  useEffect(() => {
    if (!focado) return;
    const ler = () =>
      repository
        .getPlantaoChat()
        .then((a) => {
          if (gravandoPlantao.current) return;
          setPlantao(a.ativo);
          setDesligado(!a.ativo && a.desligadoEm ? { em: a.desligadoEm, minutos: a.inativoMin } : null);
        })
        .catch(() => setPlantao(null));
    ler();
    const intervalo = setInterval(ler, INTERVALO_RECARGA_MS);
    return () => clearInterval(intervalo);
  }, [focado]);
  const gravarPlantao = async (ativo: boolean) => {
    setPlantao(ativo);
    if (ativo) setDesligado(null);
    gravandoPlantao.current = true;
    try {
      await repository.definirPlantaoChat(ativo);
    } catch (e) {
      setPlantao(!ativo);
      alertar('Não foi possível mudar', mensagemErro(e));
    } finally {
      gravandoPlantao.current = false;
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
        ? 'Sua conversa em andamento vai para um colega em atendimento (ou fica sem dono, se não houver ninguém).'
        : `Suas ${passam} conversas em andamento vão para os colegas em atendimento (ou ficam sem dono, se não houver ninguém).`,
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

  // Esc no site fecha a conversa (volta ao "Escolha uma conversa"), só
  // com a aba do chat na tela (23/12/2026). Cede a vez quando o Esc já
  // foi usado: janela aberta (o Modal do react-native-web fecha no keyup)
  // ou a caixa de texto fechando a lista do "/", a citação ou a edição
  // (ela chama preventDefault).
  useEffect(() => {
    if (Platform.OS !== 'web' || !focado || !abertaId || typeof document === 'undefined') return;
    const aoTeclar = (e: KeyboardEvent) => {
      if (e.key !== 'Escape' || e.defaultPrevented || e.isComposing) return;
      if (document.querySelector('[aria-modal="true"]')) return;
      setAbertaId(null);
    };
    document.addEventListener('keydown', aoTeclar);
    return () => document.removeEventListener('keydown', aoTeclar);
  }, [focado, abertaId]);

  const naFila = (c: ConversaChat) => c.responsavelId == null && c.situacao === 'aberta';
  const esperando = (c: ConversaChat) => c.esperandoDesde != null && !c.naoAtendimento;
  const minha = (c: ConversaChat) => c.responsavelId != null && c.responsavelId === profile?.id;

  const visiveis = useMemo(() => {
    const termo = busca.trim().toLowerCase();
    const digitos = termo.replace(/\D/g, '');
    // Sem resposta sempre no topo, quem espera há mais tempo primeiro
    // (pedido dos vendedores, 03/12/2026: respondendo outras, a que
    // esperava descia na rolagem). Depois, as demais pela mais recente.
    const porPrioridade = (a: ConversaChat, b: ConversaChat) => {
      const ea = esperando(a);
      const eb = esperando(b);
      if (ea !== eb) return ea ? -1 : 1;
      if (ea) return (a.esperandoDesde ?? '').localeCompare(b.esperandoDesde ?? '');
      return porRecentes(a, b);
    };
    return conversas.filter((c) => {
      if (filtro === 'fila' && !naFila(c)) return false;
      if (filtro === 'minhas' && !minha(c)) return false;
      if (!termo) return true;
      return (
        `${c.nomeCliente ?? ''} ${c.nomeWhatsapp ?? ''}`.toLowerCase().includes(termo) ||
        (digitos.length >= 3 && (c.telefone ?? '').includes(digitos))
      );
    }).sort(porPrioridade);
  }, [conversas, filtro, busca, profile?.id]);

  const abrir = (c: ConversaChat) => setAbertaId(c.id);

  // Foto só das conversas que aparecem na tela (identidade fixa: a
  // FlatList não aceita trocar esta função).
  const aoVerConversas = useRef(({ viewableItems }: { viewableItems: ViewToken<ConversaChat>[] }) => {
    pedirFotos(viewableItems.map((v) => v.item.id));
  }).current;

  // Todos os números contam a mesma coisa: cliente sem resposta (zera ao
  // responder/resolver). Antes "Fila" e "Minhas" contavam não lidas e a
  // Wanessa achava confuso (10/12/2026). O filtro "Sem resposta" saiu
  // (11/12/2026): a lista já põe quem espera no topo, então ele repetia
  // "Todas"; o total da loja passou para "Todas".
  const filtros: { chave: Filtro; rotulo: string; total: number }[] = [
    { chave: 'todas', rotulo: 'Todas', total: conversas.filter(esperando).length },
    { chave: 'fila', rotulo: 'Sem dono', total: conversas.filter((c) => naFila(c) && esperando(c)).length },
    { chave: 'minhas', rotulo: 'Minhas', total: conversas.filter((c) => minha(c) && esperando(c)).length },
  ];

  const lista = (
    <View style={[styles.colunaLista, duasColunas && styles.colunaListaFixa]}>
      <View style={styles.tituloLinha}>
        <Text style={[styles.titulo, styles.flex]}>Chat WhatsApp</Text>
        {/* PC da loja é compartilhado: mensagem, atendimento e crédito vão
            para quem está logado, então mostra quem é (10/12/2026) */}
        {profile && (
          <Text style={styles.voceE} numberOfLines={1}>
            Você é: <Text style={styles.voceENome}>{profile.role === 'gestor' ? 'Gestor(a)' : nomeCurto(profile.nome)}</Text>
          </Text>
        )}
      </View>
      {plantao != null && (
        <View style={styles.plantao}>
          <View style={styles.plantaoLinha}>
            <Pressable
              style={styles.plantaoRotulo}
              onPress={() => setVerAjudaPlantao((v) => !v)}
              hitSlop={6}
              accessibilityLabel="O que é Estou em atendimento"
            >
              <View style={[styles.plantaoPonto, plantao && styles.plantaoPontoLigado]} />
              <Text style={styles.plantaoTexto} numberOfLines={1}>
                Estou em atendimento
              </Text>
              <Ionicons name="information-circle-outline" size={16} color={colors.textMuted} />
            </Pressable>
            <Switch
              value={plantao}
              onValueChange={mudarPlantao}
              trackColor={{ false: colors.border, true: colors.success }}
              accessibilityLabel="Estou em atendimento"
              style={styles.plantaoSwitch}
            />
          </View>
          {/* desligado pelo banco fica sempre à vista: a pessoa precisa saber que parou de receber */}
          {profile?.role === 'vendedor' && !plantao && desligado ? (
            <Text style={[styles.plantaoDetalhe, styles.plantaoDetalheAviso]}>
              Desligado às {hora(desligado.em)}: {desligado.minutos ?? 30} min sem resposta, e um colega ficou com as
              conversas. Ligue de novo quando voltar.
            </Text>
          ) : verAjudaPlantao ? (
            <Text style={styles.plantaoDetalhe}>
              {profile?.role === 'vendedor'
                ? plantao
                  ? 'Você recebe conversas novas até a loja fechar. Sem resposta, ela passa para um colega: em 3 min no 1º contato, em 15 min no meio do atendimento.'
                  : 'Ligue para receber conversas. Ao desligar, as suas em andamento vão para os colegas.'
                : plantao
                  ? 'Você recebe os alertas de cliente sem dono até a loja fechar.'
                  : 'Ligue para receber os alertas de cliente sem dono no celular.'}
            </Text>
          ) : null}
        </View>
      )}
      {status && !status.configurado && (
        <Text style={styles.avisoConexao}>O chat ainda não foi configurado: falta informar a instância da loja.</Text>
      )}
      {status?.configurado &&
        avisosConexao(status).map((aviso) => (
          <Text key={aviso} style={styles.avisoConexao}>
            {aviso}
          </Text>
        ))}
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
                : filtro === 'fila'
                  ? 'Nenhuma conversa sem dono.'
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
                  {c.numero && (
                    <Text style={styles.itemNumero} numberOfLines={1}>
                      {c.numero}
                    </Text>
                  )}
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
      painelRecolhido={painelRecolhido}
      aoAlternarPainel={alternarPainel}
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
  painelRecolhido: boolean;
  aoAlternarPainel: () => void;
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
  painelRecolhido,
  aoAlternarPainel,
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
  const [executando, setExecutando] = useState(false);
  const [vinculando, setVinculando] = useState(false);
  const [transferindo, setTransferindo] = useState(false);
  // preço sem resposta do cliente (texto no campo + "sai sozinha às…")
  const [cobranca, setCobranca] = useState<CobrancaChat | null>(null);
  const [agora, setAgora] = useState(() => Date.now());
  // qual cobrança já pôs o texto no campo (só uma vez) e que texto
  const preenchida = useRef<{ precoMsgId: string; texto: string } | null>(null);
  const [fichaAberta, setFichaAberta] = useState(false);
  const [gravando, setGravando] = useState(false);
  const [anexando, setAnexando] = useState(false);
  const [arquivo, setArquivo] = useState<ArquivoEscolhido | null>(null);
  // mensagem que está sendo respondida (citada no próximo envio)
  const [respondendo, setRespondendo] = useState<MensagemChat | null>(null);
  // mensagem sendo editada: o texto dela vai para o campo
  const [editando, setEditando] = useState<MensagemChat | null>(null);
  // o que estava escrito antes de começar a editar (volta ao terminar)
  const rascunho = useRef('');
  // balão em destaque por um instante, depois de tocar numa citação
  const [destaque, setDestaque] = useState<string | null>(null);
  const campoRef = useRef<TextInput>(null);
  const listaRef = useRef<FlatList<MensagemChat>>(null);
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
  // "Não temos" no campo: alternativas do estoque (lib/faltaChat.ts)
  const [alternativas, setAlternativas] = useState<AlternativasFalta | null>(null);
  const [avisoFechado, setAvisoFechado] = useState(false);
  const [segurou, setSegurou] = useState(false);
  // enviar esperando a busca do estoque (ver enviar)
  const [conferindo, setConferindo] = useState(false);
  // texto para o qual "alternativas" foi calculado (o resultado fica na tela
  // enquanto digita, então pode ser de um texto anterior)
  const alternativasPara = useRef<string | null>(null);
  const textoAtual = useRef('');
  // já viu o aviso (segurou uma vez ou tocou em "Usar"): enviar não para mais
  const avisoVisto = useRef(false);
  // texto de antes do "Usar": é nele que está o produto que faltou (depois
  // o texto cita também a alternativa)
  const textoDaFalta = useRef<string | null>(null);
  // para chat_avisos_falta: o último aviso que apareceu na tela e o que o
  // vendedor fez com ele até enviar
  const usoAviso = useRef<{ aviso: AlternativasFalta | null; mostrado: boolean; segurou: boolean; usou: number | null; fechou: boolean }>({
    aviso: null,
    mostrado: false,
    segurou: false,
    usou: null,
    fechou: false,
  });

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

  // ---------- cobrança: preço sem resposta (migracao_chat_cobranca.sql) ----------
  // Relê quando chega/sai mensagem e a cada 30 s; o relógio anda a cada 15 s.
  useEffect(() => {
    if (!ativa || !conversa.podeResponder) {
      setCobranca(null);
      return;
    }
    let vivo = true;
    const ler = () =>
      repository.getCobrancaChat(conversa.id).then((c) => {
        if (vivo) setCobranca(c);
      });
    ler();
    const intervalo = setInterval(ler, INTERVALO_RECARGA_MS);
    const relogio = setInterval(() => setAgora(Date.now()), 15000);
    return () => {
      vivo = false;
      clearInterval(intervalo);
      clearInterval(relogio);
    };
  }, [conversa.id, conversa.ultimaMsgEm, conversa.podeResponder, ativa]);

  const cobrancaVisivel =
    cobranca != null && Date.parse(cobranca.avisoEm) <= agora ? cobranca : null;

  // Na hora do aviso, o texto vai para o campo (se estiver vazio). Saiu
  // sozinha, foi dispensada ou alguém escreveu ao cliente: tira o texto
  // que pusemos, se ninguém mexeu nele.
  useEffect(() => {
    if (cobrancaVisivel) {
      if (preenchida.current?.precoMsgId === cobrancaVisivel.precoMsgId) return;
      if (texto.trim() === '' && !editando) {
        mudarTexto(cobrancaVisivel.texto);
        preenchida.current = { precoMsgId: cobrancaVisivel.precoMsgId, texto: cobrancaVisivel.texto };
      }
      return;
    }
    if (preenchida.current && cobranca == null) {
      if (texto === preenchida.current.texto) mudarTexto('');
      preenchida.current = null;
    }
  }, [cobrancaVisivel?.precoMsgId, cobranca == null]);

  const naoEnviarCobranca = () => {
    const alvo = cobrancaVisivel;
    if (!alvo) return;
    setCobranca(null);
    executar('Não foi possível cancelar', () => repository.cancelarCobrancaChat(conversa.id, alvo.precoMsgId));
  };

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

  // Envios locais (texto/voz/foto/PDF): o balão sai quando a mensagem do
  // banco (mesmo id, ou mesmo arquivo) aparece.
  const todosEnvios = useEnviosLocais();
  const idsBanco = useMemo(() => new Set((mensagens ?? SEM_MENSAGENS).map((m) => m.id)), [mensagens]);
  const pathsBanco = useMemo(() => new Set((mensagens ?? SEM_MENSAGENS).map((m) => m.midiaPath)), [mensagens]);
  const locais = useMemo(
    () => todosEnvios.filter((e) => e.conversaId === conversa.id && !envioNoBanco(e, idsBanco, pathsBanco)),
    [todosEnvios, idsBanco, pathsBanco, conversa.id]
  );
  useEffect(() => {
    removerEnvios(
      todosEnvios
        .filter((e) => e.conversaId === conversa.id && envioNoBanco(e, idsBanco, pathsBanco))
        .map((e) => e.mensagem.id)
    );
  }, [todosEnvios, idsBanco, pathsBanco, conversa.id]);
  // Mídia já subiu: se o tempo real não avisar, busca
  const aguardando = locais.some((e) => e.input != null && e.mensagem.status === 'pendente');
  useEffect(() => {
    if (aguardando) {
      recarregar();
      aoMudar();
    }
  }, [aguardando]);
  // Texto já gravado: busca só ele (o tempo real também traz) e a linha da lista
  const textosGravados = locais.flatMap((e) => (e.input == null && e.idBanco ? [e.idBanco] : [])).join(',');
  useEffect(() => {
    if (!textosGravados) return;
    aoMudarMensagens(
      textosGravados.split(',').map((id): MudancaChat => ({ tipo: 'mensagem', id, conversaId: conversa.id, removida: false }))
    );
    aoMudar();
  }, [textosGravados]);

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

  textoAtual.current = texto;
  const mudarTexto = (novo: string) => {
    setTexto(novo);
    setCursor(null);
  };

  // ---------- "não temos": alternativa do estoque ----------
  // Um instante depois de parar de digitar, pergunta ao banco o que há no
  // estoque (pelo nome no texto ou no que o cliente escreveu). Mantém o
  // último resultado na tela enquanto digita, para não piscar.
  const falta = conversa.podeResponder && !editando && !gravando && pareceFalta(texto);
  useEffect(() => {
    if (!falta) {
      setAlternativas(null);
      alternativasPara.current = null;
      setAvisoFechado(false);
      setSegurou(false);
      avisoVisto.current = false;
      textoDaFalta.current = null;
      usoAviso.current = { aviso: null, mostrado: false, segurou: false, usou: null, fechou: false };
      return;
    }
    let vivo = true;
    const espera = setTimeout(() => {
      repository
        .getAlternativasFaltaChat(conversa.id, texto)
        .then((r) => {
          if (!vivo) return;
          setAlternativas(r);
          alternativasPara.current = texto;
        })
        .catch(() => {
          // sem aviso: o vendedor segue normal
        });
    }, 300);
    return () => {
      vivo = false;
      clearTimeout(espera);
    };
  }, [falta, texto, conversa.id]);
  const avisoVisivel = falta && !avisoFechado ? alternativas : null;
  useEffect(() => {
    if (avisoVisivel) {
      usoAviso.current.aviso = avisoVisivel;
      usoAviso.current.mostrado = true;
    }
  }, [avisoVisivel]);

  const usarAlternativa = (frase: string, codigo: number) => {
    usoAviso.current.usou = codigo;
    textoDaFalta.current ??= texto;
    mudarTexto(juntarFrase(texto, frase));
    setSegurou(false);
    avisoVisto.current = true;
    // o texto agora cita o produto escolhido: nova busca acharia ele mesmo
    setAvisoFechado(true);
    campoRef.current?.focus();
  };

  const escolherResposta = (r: RespostaRapida) => {
    if (!comando) return;
    const pronta = preencherResposta(r.texto, {
      cliente: primeiroNome(conversa.nomeCliente) ?? primeiroNome(conversa.nomeWhatsapp),
      vendedor: primeiroNome(profile?.nome),
    });
    mudarTexto(inserirResposta(texto, comando, pronta));
    campoRef.current?.focus();
  };

  // Botão ⚡ (no celular "/" dá mais trabalho): abre a mesma lista.
  const abrirRespostas = () => {
    if (!comando) mudarTexto(texto + (texto && !/\s$/.test(texto) ? ' ' : '') + '/');
    setOcultoPara(null);
    campoRef.current?.focus();
  };

  // Balão na hora e campo livre pra próxima: não espera o banco nem as
  // recargas. Se falhar, o balão fica vermelho com "Tentar de novo" — o
  // texto não se perde.
  const enviar = () => {
    const limpo = texto.trim();
    if (!limpo) return;
    // "/ob" sozinho nunca vai pro cliente: vira o texto, para conferir
    const exata = comando && sugestoes.find((r) => r.atalho === comando.termo);
    if (exata && limpo === `/${exata.atalho}`) {
      escolherResposta(exata);
      return;
    }
    if (editando) {
      const alvo = editando;
      terminarEdicao();
      if (limpo !== alvo.texto) {
        executar('Não foi possível editar', () => repository.editarMensagemChat(alvo.id, limpo));
      }
      return;
    }
    if (conferindo) return;
    // "Não temos" enviado antes de a busca do estoque voltar: o enviar
    // espera por ela (até 4 s). Em 22-23/12, 12 de 19 "não temos" saíram
    // sem o aviso ter aparecido: a busca leva ~0,8 s, às vezes 4 s, e o
    // vendedor digita "não temos" e envia na hora.
    if (falta && !avisoFechado && !avisoVisto.current && alternativasPara.current !== texto) {
      const alvo = texto;
      setConferindo(true);
      Promise.race([
        repository.getAlternativasFaltaChat(conversa.id, alvo),
        new Promise<null>((ok) => setTimeout(() => ok(null), 4000)),
      ])
        .catch(() => null)
        .then((r) => {
          if (!montada.current) return;
          setConferindo(false);
          if (r) {
            setAlternativas(r);
            alternativasPara.current = alvo;
          }
          // continuou digitando enquanto esperava: não manda o texto velho
          if (textoAtual.current !== alvo) return;
          if (r && temOpcao(r)) {
            avisoVisto.current = true;
            usoAviso.current = { ...usoAviso.current, aviso: r, mostrado: true, segurou: true };
            setSegurou(true);
            return;
          }
          if (r) usoAviso.current.aviso = r;
          despachar(limpo);
        });
      return;
    }
    // "Não temos" com opção no estoque que o vendedor ainda não viu: o
    // primeiro enviar só chama a atenção; o segundo manda assim mesmo.
    if (avisoVisivel && temOpcao(avisoVisivel) && !avisoVisto.current) {
      avisoVisto.current = true;
      usoAviso.current.segurou = true;
      setSegurou(true);
      return;
    }
    despachar(limpo);
  };

  const despachar = (limpo: string) => {
    // "Não temos" enviado: o produto vai para Produto em falta como
    // detectado pela IA (o banco acha qual é; sem produto, não grava)
    if (falta) {
      const uso = usoAviso.current;
      repository
        .registrarAvisoFaltaChat(conversa.id, limpo, {
          mostrado: uso.mostrado,
          segurou: uso.segurou,
          usou: uso.usou,
          fechou: uso.fechou,
          aviso: resumoAviso(uso.aviso ?? alternativas),
        })
        .catch(() => {
          // só medição: a mensagem segue mesmo se falhar
        });
      repository.registrarFaltaIaChat(conversa.id, textoDaFalta.current ?? limpo).catch(() => {
        // a lista de faltas é extra: a mensagem segue mesmo se falhar
      });
      textoDaFalta.current = null;
    }
    mudarTexto('');
    enviarTexto(conversa.id, limpo, respondendo);
    setRespondendo(null);
  };

  // ---------- editar e apagar (até 10 min) ----------
  const terminarEdicao = () => {
    setEditando(null);
    mudarTexto(rascunho.current);
    rascunho.current = '';
  };

  const editar = usarEstavel((m: MensagemChat) => {
    if (!podeMexer(m)) {
      alertar('Não dá mais para editar', 'Só nos primeiros 10 minutos depois do envio.');
      return;
    }
    if (!editando) rascunho.current = texto;
    setRespondendo(null);
    setAnexando(false);
    setEditando(m);
    mudarTexto(m.texto ?? '');
    campoRef.current?.focus();
  });

  const apagar = usarEstavel((m: MensagemChat) => {
    if (!podeMexer(m)) {
      alertar('Não dá mais para apagar', 'Só nos primeiros 10 minutos depois do envio.');
      return;
    }
    confirmar(
      'Apagar para todos?',
      'A mensagem some da conversa do cliente; no WhatsApp dele fica "Esta mensagem foi apagada".',
      () => {
        if (editando?.id === m.id) terminarEdicao();
        executar('Não foi possível apagar', () => repository.apagarMensagemChat(m.id));
      },
      { textoConfirmar: 'Apagar', destrutivo: true }
    );
  });

  const enviarArquivo = (input: Parameters<typeof enviarMidia>[1]) => {
    enviarMidia(conversa.id, input, respondendo);
    setRespondendo(null);
  };

  const responder = usarEstavel((m: MensagemChat) => {
    if (ehEnvioLocal(m.id)) return;
    setRespondendo(m);
    campoRef.current?.focus();
  });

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

  // Tocar na citação: leva até a mensagem original e pisca ela.
  const timerDestaque = useRef<ReturnType<typeof setTimeout> | null>(null);
  useEffect(() => () => {
    if (timerDestaque.current) clearTimeout(timerDestaque.current);
  }, []);
  const abrirCitada = usarEstavel((m: MensagemChat) => {
    const index = m.respostaId ? invertidas.findIndex((x) => x.id === m.respostaId) : -1;
    if (index < 0) {
      if (m.respostaId && temMais) {
        alertar('Mensagem mais antiga', 'Toque em "Ver mensagens anteriores" para chegar até ela.');
      }
      return;
    }
    listaRef.current?.scrollToIndex({ index, viewPosition: 0.5, animated: true });
    setDestaque(m.respostaId);
    if (timerDestaque.current) clearTimeout(timerDestaque.current);
    timerDestaque.current = setTimeout(() => setDestaque(null), 1600);
  });

  // Sem confirmação (pedido do usuário, 05/12/2026): um toque já resolve.
  // Se o cliente escrever de novo, volta para quem estava com ela.
  const resolver = () =>
    executar('Não foi possível resolver', async () => {
      await repository.resolverConversaChat(conversa.id);
      aoVoltar?.();
    });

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
  // do "/" aberta: setas escolhem, Enter/Tab inserem, Esc fecha. Sem a
  // lista, Esc cancela a resposta com citação.
  const aoTeclar = (e: any) => {
    if (Platform.OS !== 'web' || e.nativeEvent.isComposing) return; // acento/ideograma em composição
    const tecla = e.nativeEvent.key;
    if (tecla === 'Escape' && (listaAberta || respondendo || editando)) {
      e.preventDefault();
      if (listaAberta) setOcultoPara(texto);
      else if (editando) terminarEdicao();
      else setRespondendo(null);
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

  // Gaveta do painel: a largura desliza entre 0 e LARGURA_PAINEL; o
  // conteúdo fica com largura fixa por dentro (não se espreme no meio).
  const larguraPainel = useRef(new Animated.Value(painelRecolhido ? 0 : LARGURA_PAINEL)).current;
  useEffect(() => {
    Animated.timing(larguraPainel, {
      toValue: painelRecolhido ? 0 : LARGURA_PAINEL,
      duration: 240,
      easing: Easing.out(Easing.cubic),
      useNativeDriver: false,
    }).start();
  }, [painelRecolhido, larguraPainel]);

  const corpo = (
    <EvitarTeclado style={styles.flex}>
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
            {conversa.numero ? ` · WhatsApp ${conversa.numero}` : ''}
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
                : 'Sem dono'}
        </Text>
        {executando && <ActivityIndicator size="small" />}
        {!minha && (
          <Botao
            rotulo="Assumir"
            desabilitado={executando}
            aoTocar={() => executar('Não foi possível assumir', () => repository.assumirConversaChat(conversa.id))}
          />
        )}
        {conversa.situacao === 'aberta' && !conversa.naoAtendimento && (
          <Botao rotulo="Transferir" desabilitado={executando} aoTocar={() => setTransferindo(true)} />
        )}
        <Botao
          rotulo={conversa.naoAtendimento ? 'É atendimento' : 'Não é atendimento'}
          desabilitado={executando}
          aoTocar={marcarAtendimento}
        />
        {conversa.situacao === 'aberta' && <Botao rotulo="Resolvido"desabilitado={executando} aoTocar={resolver} />}
      </View>

      {erro && <Text style={styles.avisoConexao}>Não foi possível carregar as mensagens: {erro}</Text>}
      {mensagens == null ? (
        <View style={styles.flex}>{!erro && <ActivityIndicator style={styles.espera} />}</View>
      ) : (
        <FlatList
          ref={listaRef}
          style={styles.mensagens}
          contentContainerStyle={styles.mensagensConteudo}
          inverted
          data={invertidas}
          keyExtractor={chaveMensagem}
          keyboardShouldPersistTaps="handled"
          // sem getItemLayout (altura varia): chega perto e tenta de novo
          onScrollToIndexFailed={(info) => {
            listaRef.current?.scrollToOffset({ offset: info.averageItemLength * info.index, animated: true });
            setTimeout(() => {
              if (info.index < invertidas.length) {
                listaRef.current?.scrollToIndex({ index: info.index, viewPosition: 0.5, animated: true });
              }
            }, 300);
          }}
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
                  nomeCliente={nomeConversa(conversa)}
                  destacada={destaque === m.id}
                  podeReenviar={conversa.podeResponder}
                  aoReenviar={reenviar}
                  aoBaixarDeNovo={baixarDeNovo}
                  aoDescartar={descartar}
                  aoResponder={conversa.podeResponder ? responder : undefined}
                  aoAbrirCitada={abrirCitada}
                  aoEditar={conversa.podeResponder ? editar : undefined}
                  aoApagar={apagar}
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

      {conversa.podeResponder && cobrancaVisivel && !editando && (
        <View style={styles.respondendo}>
          <Ionicons name="time-outline" size={18} color={colors.navy} />
          <View style={styles.flex}>
            <Text style={styles.editandoTitulo}>Cliente não respondeu o preço</Text>
            <Text style={styles.citacaoTexto} numberOfLines={2}>
              “{cobrancaVisivel.texto}” sai sozinha às {hora(cobrancaVisivel.envioEm)} se ninguém enviar.
            </Text>
          </View>
          <Pressable onPress={naoEnviarCobranca} hitSlop={8} disabled={executando}>
            <Text style={styles.reenviar}>Não enviar</Text>
          </Pressable>
        </View>
      )}

      {conferindo && !avisoVisivel && (
        <Text style={styles.conferindo}>Conferindo o estoque antes de enviar…</Text>
      )}
      {avisoVisivel && (
        <AvisoFalta
          aviso={avisoVisivel}
          segurou={segurou}
          aoUsar={usarAlternativa}
          aoFechar={() => {
            usoAviso.current.fechou = true;
            setAvisoFechado(true);
          }}
        />
      )}

      {conversa.podeResponder && respondendo && (
        <View style={styles.respondendo}>
          <View style={styles.flex}>
            <Citacao
              direcao={respondendo.direcao}
              autor={autorCitada(respondendo.direcao, respondendo.nomeAutor, nomeConversa(conversa))}
              texto={textoCitada(respondendo.tipo, respondendo.texto)}
            />
          </View>
          <Pressable onPress={() => setRespondendo(null)} hitSlop={10} accessibilityLabel="Cancelar resposta">
            <Ionicons name="close" size={22} color={colors.textSecondary} />
          </Pressable>
        </View>
      )}

      {conversa.podeResponder && editando && (
        <View style={styles.respondendo}>
          <Ionicons name="pencil" size={18} color={colors.navy} />
          <View style={styles.flex}>
            <Text style={styles.editandoTitulo}>Editando mensagem</Text>
            <Text style={styles.citacaoTexto} numberOfLines={1}>
              {editando.texto}
            </Text>
          </View>
          <Pressable onPress={terminarEdicao} hitSlop={10} accessibilityLabel="Cancelar edição">
            <Ionicons name="close" size={22} color={colors.textSecondary} />
          </Pressable>
        </View>
      )}

      {conversa.podeResponder && gravando ? (
        <GravadorAudio
          ativa={ativa}
          aoFechar={() => setGravando(false)}
          aoEnviar={enviarArquivo}
        />
      ) : conversa.podeResponder ? (
        <View style={[styles.escrever, (respondendo || editando) && styles.semBordaTopo]}>
          {!editando && (
            <Pressable
              style={styles.anexar}
              onPress={() => setAnexando((a) => !a)}
              accessibilityLabel="Anexar foto ou PDF"
            >
              <Ionicons name={anexando ? 'close' : 'attach'} size={24} color={colors.navy} />
            </Pressable>
          )}
          <Pressable style={styles.anexar} onPress={abrirRespostas} accessibilityLabel="Respostas rápidas">
            <Ionicons name="flash-outline" size={22} color={colors.navy} />
          </Pressable>
          <TextInput
            ref={campoRef}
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
          {!editando && !texto.trim() && suportaGravar() ? (
            <Pressable style={styles.enviar} onPress={() => setGravando(true)} accessibilityLabel="Gravar áudio">
              <Ionicons name="mic" size={22} color={colors.white} />
            </Pressable>
          ) : (
            <Pressable
              style={[styles.enviar, (!texto.trim() || conferindo) && styles.desabilitado]}
              onPress={enviar}
              disabled={!texto.trim() || conferindo}
              accessibilityLabel={conferindo ? 'Conferindo o estoque' : editando ? 'Salvar edição' : 'Enviar mensagem'}
            >
              {conferindo ? (
                <ActivityIndicator size="small" color={colors.white} />
              ) : (
                <Ionicons name={editando ? 'checkmark' : 'send'} size={20} color={colors.white} />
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
          aoEnviar={(legenda) => enviarArquivo({ ...arquivo, texto: legenda })}
        />
      )}

      {gerenciando && (
        <GerenciarRespostas
          respostas={respostas}
          ehGestor={profile?.role === 'gestor'}
          aoFechar={() => {
            setGerenciando(false);
            campoRef.current?.focus();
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

      {transferindo && (
        <TransferirConversa
          conversa={conversa}
          euId={profile?.id ?? null}
          aoFechar={() => setTransferindo(false)}
          aoEscolher={(paraId) => {
            setTransferindo(false);
            executar('Não foi possível transferir', () => repository.transferirConversaChat(conversa.id, paraId));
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
    </EvitarTeclado>
  );

  if (!painelAoLado) return corpo;
  return (
    <View style={[styles.flex, styles.comPainel]}>
      {corpo}
      <Animated.View style={[styles.gaveta, { width: larguraPainel }]}>
        <View style={styles.gavetaConteudo} pointerEvents={painelRecolhido ? 'none' : 'auto'}>
          <View style={styles.colunaPainel}>{painel}</View>
        </View>
        <Pressable
          onPress={aoAlternarPainel}
          style={(estado) => [styles.alca, (estado as { hovered?: boolean }).hovered && styles.alcaHover]}
          accessibilityRole="button"
          accessibilityLabel={painelRecolhido ? 'Mostrar os dados do cliente' : 'Recolher os dados do cliente'}
        >
          <Ionicons name={painelRecolhido ? 'chevron-back' : 'chevron-forward'} size={14} color={colors.navy} />
        </Pressable>
      </Animated.View>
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

interface CitacaoProps {
  direcao: MensagemChat['direcao'] | null;
  autor: string;
  texto: string;
  aoTocar?: () => void;
}

function Citacao({ direcao, autor, texto, aoTocar }: CitacaoProps) {
  const cor = COR_CITADA[direcao ?? 'enviada'];
  return (
    <Pressable
      style={[styles.citacao, { borderLeftColor: cor }]}
      onPress={aoTocar}
      disabled={!aoTocar}
      accessibilityLabel={`Resposta a ${autor}: ${texto}`}
    >
      <Text style={[styles.citacaoAutor, { color: cor }]} numberOfLines={1}>
        {autor}
      </Text>
      <Text style={styles.citacaoTexto} numberOfLines={2}>
        {texto}
      </Text>
    </Pressable>
  );
}

// Arrastar o balão para a direita = responder, como no WhatsApp. Só no
// celular: no navegador arrastar seleciona o texto, e lá a resposta sai
// pelo botão que aparece ao passar o mouse.
const ARRASTO_RESPONDER = 60;

function usarArrastoResponder(aoResponder: (() => void) | null) {
  const x = useRef(new Animated.Value(0)).current;
  const acao = useRef(aoResponder);
  acao.current = aoResponder;
  const pan = useMemo(() => {
    const voltar = () => Animated.spring(x, { toValue: 0, useNativeDriver: true, bounciness: 4 }).start();
    return PanResponder.create({
      // só arrasto claramente horizontal: o vertical continua rolando a lista
      onMoveShouldSetPanResponder: (_, g) => acao.current != null && g.dx > 12 && Math.abs(g.dx) > Math.abs(g.dy) * 2,
      onPanResponderTerminationRequest: () => false,
      onPanResponderMove: (_, g) => x.setValue(Math.max(0, Math.min(g.dx, ARRASTO_RESPONDER + 20))),
      onPanResponderRelease: (_, g) => {
        if (g.dx >= ARRASTO_RESPONDER) acao.current?.();
        voltar();
      },
      onPanResponderTerminate: voltar,
    });
  }, [x]);
  const opacidade = x.interpolate({ inputRange: [0, ARRASTO_RESPONDER], outputRange: [0, 1], extrapolate: 'clamp' });
  return { x, opacidade, handlers: Platform.OS === 'web' ? {} : pan.panHandlers };
}

interface BalaoProps {
  mensagem: MensagemChat;
  nomeCliente: string;
  destacada: boolean;
  podeReenviar: boolean;
  aoReenviar: (m: MensagemChat) => void;
  aoBaixarDeNovo: (m: MensagemChat) => void;
  aoDescartar: (m: MensagemChat) => void;
  // ausente = prazo de resposta encerrado
  aoResponder?: (m: MensagemChat) => void;
  aoAbrirCitada: (m: MensagemChat) => void;
  // ausente = prazo de resposta encerrado (o campo de texto some)
  aoEditar?: (m: MensagemChat) => void;
  aoApagar: (m: MensagemChat) => void;
}

// Só no celular: o toque longo abre o menu (no navegador o balão comum
// deixa selecionar o texto).
const BalaoPressionavel = Animated.createAnimatedComponent(Pressable);

const Balao = React.memo(function Balao({
  mensagem: m,
  nomeCliente,
  destacada,
  podeReenviar,
  aoReenviar,
  aoBaixarDeNovo,
  aoDescartar,
  aoResponder,
  aoAbrirCitada,
  aoEditar,
  aoApagar,
}: BalaoProps) {
  const enviada = m.direcao === 'enviada';
  const apagada = m.apagadaEm != null;
  const falhou = m.status === 'falhou' && !apagada;
  // envio local ainda não tem id no banco: não dá pra citar
  const responder = aoResponder && !ehEnvioLocal(m.id) && !apagada ? () => aoResponder(m) : null;
  const arrasto = usarArrastoResponder(responder);
  const [mouseSobre, setMouseSobre] = useState(false);
  const temCitada = !apagada && (m.respostaId != null || m.respostaTexto != null || m.respostaDirecao != null);
  // calculado a cada desenho (o mouse entrando já redesenha)
  const mexivel = podeMexer(m);
  const editar = mexivel && m.tipo === 'texto' && aoEditar ? () => aoEditar(m) : null;
  const apagar = mexivel ? () => aoApagar(m) : null;
  const aCaminho = m.acaoStatus === 'pendente' || m.acaoStatus === 'enviando';
  const abrirMenu = () => {
    if (!podeMexer(m)) return;
    Alert.alert('Mensagem', 'Até 10 minutos depois do envio.', [
      ...(m.tipo === 'texto' && aoEditar ? [{ text: 'Editar', onPress: () => aoEditar(m) }] : []),
      { text: 'Apagar', style: 'destructive' as const, onPress: () => aoApagar(m) },
      { text: 'Cancelar', style: 'cancel' as const },
    ]);
  };
  const toqueLongo = Platform.OS !== 'web' && apagar != null;
  const Caixa: React.ElementType = toqueLongo ? BalaoPressionavel : Animated.View;
  const hover =
    Platform.OS === 'web' && (responder || apagar)
      ? {
          // move também: balão que nasce embaixo do mouse não recebe "enter"
          onPointerEnter: () => setMouseSobre(true),
          onPointerMove: () => setMouseSobre(true),
          onPointerLeave: () => setMouseSobre(false),
        }
      : {};
  return (
    <View {...arrasto.handlers} {...hover}>
      <Caixa
        {...(toqueLongo ? { onLongPress: abrirMenu, delayLongPress: 350 } : {})}
        style={[
          styles.balao,
          enviada ? styles.balaoEnviado : styles.balaoRecebido,
          falhou && styles.balaoFalhou,
          destacada && styles.balaoDestacado,
          { transform: [{ translateX: arrasto.x }] },
        ]}
      >
        {responder && Platform.OS !== 'web' && (
          <Animated.View style={[styles.arrastoIcone, { opacity: arrasto.opacidade }]} pointerEvents="none">
            <Ionicons name="arrow-undo" size={18} color={colors.navy} />
          </Animated.View>
        )}
        {mouseSobre && (responder || editar || apagar) && (
          // do lado de fora do balão; a resposta fica mais perto dele
          <View style={[styles.acoesMouse, enviada ? styles.acoesMouseEnviada : styles.acoesMouseRecebida]}>
            {apagar && (
              <Pressable style={styles.botaoMouse} onPress={apagar} accessibilityLabel="Apagar para todos">
                <Ionicons name="trash-outline" size={15} color={colors.red} />
              </Pressable>
            )}
            {editar && (
              <Pressable style={styles.botaoMouse} onPress={editar} accessibilityLabel="Editar">
                <Ionicons name="pencil" size={15} color={colors.navy} />
              </Pressable>
            )}
            {responder && (
              <Pressable style={styles.botaoMouse} onPress={responder} accessibilityLabel="Responder">
                <Ionicons name="arrow-undo" size={16} color={colors.navy} />
              </Pressable>
            )}
          </View>
        )}
        {enviada && m.nomeAutor && <Text style={styles.balaoAutor}>{nomeCurto(m.nomeAutor)}</Text>}
        {temCitada && (
          <Citacao
            direcao={m.respostaDirecao}
            autor={autorCitada(m.respostaDirecao, m.respostaAutor, nomeCliente)}
            texto={textoCitada(m.respostaTipo, m.respostaTexto, m.respostaApagada)}
            aoTocar={m.respostaId ? () => aoAbrirCitada(m) : undefined}
          />
        )}
        {apagada ? (
          <>
            <View style={styles.linha}>
              <Ionicons name="ban-outline" size={14} color={colors.textMuted} />
              <Text style={styles.balaoApagada}>Mensagem apagada</Text>
            </View>
            {/* só o gestor recebe o original */}
            {!!m.textoOriginal && (
              <Text style={styles.balaoOriginal} selectable>
                Original: {m.textoOriginal}
              </Text>
            )}
          </>
        ) : (
          <>
            {m.tipo !== 'texto' &&
              (ROTULO_SEM_ARQUIVO[m.tipo] ? (
                <Text style={styles.balaoMidia}>{ROTULO_SEM_ARQUIVO[m.tipo]} · veja no celular da loja</Text>
              ) : (
                <MidiaBalao mensagem={m} aoBaixarDeNovo={() => aoBaixarDeNovo(m)} />
              ))}
            {/* documento sem legenda chega com o nome do arquivo no texto */}
            {!!m.texto && !(m.tipo === 'documento' && m.midiaStatus === 'pronta' && (!m.midiaNome || m.texto === m.midiaNome)) && (
              // no celular, o toque longo é do menu enquanto der para editar/apagar
              <Text style={styles.balaoTexto} selectable={!toqueLongo}>
                {m.texto}
              </Text>
            )}
          </>
        )}
        <View style={styles.balaoRodape}>
          {aCaminho && <Text style={styles.balaoHora}>atualizando no WhatsApp…</Text>}
          {m.editadaEm != null && !apagada && (
            <Pressable
              disabled={!m.textoOriginal}
              onPress={() => alertar('Texto antes da edição', m.textoOriginal ?? '')}
              hitSlop={6}
            >
              <Text style={[styles.balaoHora, !!m.textoOriginal && styles.balaoEditadaGestor]}>Editada</Text>
            </Pressable>
          )}
          <Text style={styles.balaoHora}>{hora(m.criadoEm)}</Text>
          {enviada && !apagada && <IconeStatus status={m.status} />}
        </View>
        {m.acaoStatus === 'falhou' && !!m.acaoErro && <Text style={styles.balaoErro}>{m.acaoErro}</Text>}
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
      </Caixa>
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

interface TransferirConversaProps {
  conversa: ConversaChat;
  euId: string | null;
  aoFechar: () => void;
  aoEscolher: (paraId: string) => void;
}

// Lista quem está com "Estou em atendimento" ligado (menos o dono atual
// e quem está transferindo: para ficar com ela, é "Assumir").
function TransferirConversa({ conversa, euId, aoFechar, aoEscolher }: TransferirConversaProps) {
  const [pessoas, setPessoas] = useState<PessoaEmAtendimento[] | null>(null);
  const [erro, setErro] = useState<string | null>(null);

  useEffect(() => {
    let vivo = true;
    repository
      .getEmAtendimentoChat()
      .then((lista) => vivo && setPessoas(lista.filter((p) => p.id !== conversa.responsavelId && p.id !== euId)))
      .catch((e) => vivo && setErro(mensagemErro(e)));
    return () => {
      vivo = false;
    };
  }, [conversa.responsavelId, euId]);

  return (
    <Modal visible transparent animationType="fade" onRequestClose={aoFechar}>
      <Pressable style={styles.modalFundo} onPress={aoFechar}>
        <Pressable style={styles.modal} onPress={() => {}}>
          <Text style={styles.modalTitulo}>Transferir para…</Text>
          <Text style={styles.modalDetalhe}>
            {nomeConversa(conversa)}
            {conversa.nomeResponsavel ? ` · hoje com ${nomeCurto(conversa.nomeResponsavel)}` : ' · sem dono'}
          </Text>
          {erro && <Text style={styles.modalDetalhe}>Não foi possível carregar: {erro}</Text>}
          {!erro && pessoas == null && <ActivityIndicator />}
          {pessoas != null && pessoas.length === 0 && (
            <Text style={styles.modalDetalhe}>Ninguém mais está com "Estou em atendimento" ligado agora.</Text>
          )}
          {pessoas?.map((p) => (
            <Pressable key={p.id} style={styles.resultado} onPress={() => aoEscolher(p.id)}>
              <Text style={styles.resultadoNome} numberOfLines={1}>
                {nomeCurto(p.nome)}
              </Text>
              <Text style={styles.modalDetalhe}>
                {p.esperando === 0
                  ? 'Ninguém esperando resposta'
                  : p.esperando === 1
                    ? '1 cliente esperando resposta'
                    : `${p.esperando} clientes esperando resposta`}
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
      {/* Modal fica fora do EvitarTeclado da conversa: sem este, os
          resultados e o Fechar ficavam debaixo do teclado no Android. */}
      <EvitarTeclado style={styles.flex}>
      <Pressable style={styles.modalFundo} onPress={aoFechar}>
        <Pressable style={[styles.modal, styles.modalComTeclado]} onPress={() => {}}>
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
          <ScrollView style={styles.resultadosLista} keyboardShouldPersistTaps="handled">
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
          </ScrollView>
          <Pressable style={styles.modalFechar} onPress={aoFechar}>
            <Text style={styles.botaoTexto}>Fechar</Text>
          </Pressable>
        </Pressable>
      </Pressable>
      </EvitarTeclado>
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
  gaveta: { flexGrow: 0, flexShrink: 0, zIndex: 2 },
  // conteúdo preso à direita: ao fechar, ele sai deslizando pela borda
  gavetaConteudo: { flex: 1, overflow: 'hidden', alignItems: 'flex-end' },
  alca: {
    position: 'absolute',
    left: -16,
    top: '50%',
    marginTop: -32,
    width: 16,
    height: 64,
    alignItems: 'center',
    justifyContent: 'center',
    borderTopLeftRadius: 8,
    borderBottomLeftRadius: 8,
    borderWidth: 1,
    borderRightWidth: 0,
    borderColor: colors.border,
    backgroundColor: colors.white,
    shadowColor: '#000',
    shadowOpacity: 0.08,
    shadowRadius: 4,
    shadowOffset: { width: -1, height: 0 },
  },
  alcaHover: { backgroundColor: '#E8EEF7' },
  colunaPainel: {
    flex: 1,
    width: LARGURA_PAINEL,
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
  titulo: { fontSize: 18, fontWeight: '700', color: colors.textPrimary, marginBottom: 4 },
  tituloLinha: { flexDirection: 'row', alignItems: 'baseline', gap: 8 },
  voceE: { fontSize: 12, color: colors.textSecondary, maxWidth: '55%' },
  voceENome: { fontWeight: '700', color: colors.navy },
  // uma linha só, sem cartão: o cartão de 3 linhas empurrava a lista no celular
  plantao: { marginBottom: 6 },
  plantaoLinha: { flexDirection: 'row', alignItems: 'center', gap: 8, minHeight: 32 },
  plantaoRotulo: { flex: 1, flexDirection: 'row', alignItems: 'center', gap: 6, minWidth: 0 },
  plantaoPonto: { width: 8, height: 8, borderRadius: 4, backgroundColor: colors.border },
  plantaoPontoLigado: { backgroundColor: colors.success },
  plantaoTexto: { flexShrink: 1, fontSize: 13, fontWeight: '600', color: colors.textPrimary },
  plantaoSwitch: { marginVertical: -6 },
  plantaoDetalhe: { fontSize: 11, color: colors.textSecondary, marginBottom: 2 },
  plantaoDetalheAviso: { color: '#9A3412' },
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
    paddingVertical: 7,
    fontSize: 14,
    color: colors.textPrimary,
  },
  filtros: { flexDirection: 'row', flexWrap: 'wrap', gap: 6, marginTop: 8, marginBottom: 6 },
  filtro: {
    paddingHorizontal: 12,
    paddingVertical: 5,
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
  itemNumero: {
    fontSize: 10,
    fontWeight: '700',
    color: colors.navy,
    borderWidth: 1,
    borderColor: colors.navy,
    borderRadius: 4,
    paddingHorizontal: 4,
    paddingVertical: 1,
    overflow: 'hidden',
  },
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
  balaoDestacado: { backgroundColor: '#FEF3C7' },
  citacao: {
    borderLeftWidth: 4,
    borderRadius: 6,
    backgroundColor: 'rgba(0, 0, 0, 0.05)',
    paddingHorizontal: 8,
    paddingVertical: 4,
    marginBottom: 4,
  },
  citacaoAutor: { fontSize: 12, fontWeight: '700' },
  citacaoTexto: { fontSize: 13, color: colors.textSecondary },
  // acompanha o balão, do lado de fora à esquerda
  arrastoIcone: {
    position: 'absolute',
    left: -30,
    top: 0,
    bottom: 0,
    justifyContent: 'center',
  },
  acoesMouse: { position: 'absolute', top: 4, flexDirection: 'row', gap: 4 },
  acoesMouseRecebida: { left: '100%', paddingLeft: 6 },
  acoesMouseEnviada: { right: '100%', paddingRight: 6 },
  botaoMouse: {
    width: 28,
    height: 28,
    borderRadius: 14,
    alignItems: 'center',
    justifyContent: 'center',
    backgroundColor: colors.white,
    borderWidth: 1,
    borderColor: colors.border,
  },
  semBordaTopo: { borderTopWidth: 0 },
  respondendo: {
    flexDirection: 'row',
    alignItems: 'center',
    gap: 10,
    paddingHorizontal: 12,
    paddingTop: 8,
    backgroundColor: colors.white,
    borderTopWidth: 1,
    borderTopColor: colors.border,
  },
  balaoAutor: { fontSize: 11, fontWeight: '700', color: colors.navyLight, marginBottom: 2 },
  balaoMidia: { fontSize: 13, fontStyle: 'italic', color: colors.textSecondary },
  balaoTexto: { fontSize: 15, lineHeight: 20, color: colors.textPrimary },
  balaoRodape: { flexDirection: 'row', alignSelf: 'flex-end', alignItems: 'center', gap: 4, marginTop: 2 },
  balaoHora: { fontSize: 10, color: colors.textSecondary },
  balaoErro: { fontSize: 12, color: '#991B1B', marginTop: 4 },
  balaoApagada: { fontSize: 14, fontStyle: 'italic', color: colors.textSecondary },
  balaoOriginal: { fontSize: 12, fontStyle: 'italic', color: colors.textMuted, marginTop: 4 },
  balaoEditadaGestor: { textDecorationLine: 'underline' },
  editandoTitulo: { fontSize: 12, fontWeight: '700', color: colors.navy },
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
  conferindo: {
    fontSize: 12,
    color: '#92400E',
    paddingHorizontal: 12,
    paddingVertical: 6,
    backgroundColor: '#FFFBEB',
    borderTopWidth: 1,
    borderTopColor: '#FDE68A',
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
  // Com o teclado aberto a janela encolhe; a lista de resultados rola em
  // vez de empurrar o botão Fechar para fora da tela.
  modalComTeclado: { maxHeight: '100%' },
  resultadosLista: { flexGrow: 0, flexShrink: 1 },
  modalTitulo: { fontSize: 16, fontWeight: '700', color: colors.textPrimary },
  modalDetalhe: { fontSize: 12, color: colors.textSecondary },
  resultado: { paddingVertical: 8, borderBottomWidth: StyleSheet.hairlineWidth, borderBottomColor: colors.border },
  resultadoNome: { fontSize: 14, color: colors.textPrimary },
  modalFechar: { alignSelf: 'flex-end', padding: 8 },
});

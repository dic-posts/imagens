#!/bin/bash
# Instalador do Socialbot. Nao altera AdGuard, E2Guardian, Squid, Nginx nem firewall.
# Remover: sudo systemctl disable --now socialbot
set -euo pipefail
ENVF=/etc/socialbot/socialbot.env
[ "$(id -u)" -eq 0 ] || { echo "Rode com: sudo bash $0"; exit 1; }
id socialbot >/dev/null 2>&1 || { echo "Falta o usuario socialbot"; exit 1; }
[ -s "$ENVF" ] || { echo "Falta $ENVF"; exit 1; }
B="$(date +%Y%m%d-%H%M%S)"
for f in "$ENVF" /opt/socialbot/socialbot.py /etc/systemd/system/socialbot.service; do
  [ ! -e "$f" ] || cp -a "$f" "$f.bak-$B"
done
if ! grep -q '^GH_TOKEN=.' "$ENVF"; then
  read -rp "Repositorio do GitHub (usuario/nome): " R
  [[ "$R" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "Formato invalido. Exemplo: luciano/dic-posts"; exit 1; }
  read -rsp "Cole a chave do GitHub UMA vez e aperte Enter: " G; echo
  [[ "$G" =~ ^(github_pat_|ghp_)[A-Za-z0-9_]+$ ]] || { echo "Isso nao parece uma chave do GitHub. Nada foi salvo."; exit 1; }
  sed -i '/^GH_/d' "$ENVF"
  printf 'GH_REPO=%s\nGH_TOKEN=%s\n' "$R" "$G" >> "$ENVF"
fi
install -d -m 755 /opt/socialbot
cat > /opt/socialbot/socialbot.py <<'FIM_PY'
#!/usr/bin/env python3
"""Socialbot: recebe foto + legenda no Telegram, pede aprovacao e publica no Instagram.
So usa a biblioteca padrao do Python. Nunca grava chaves no log."""
import base64, json, os, sys, time, urllib.error, urllib.parse, urllib.request
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo

GRAPH = "https://graph.facebook.com/v26.0"
TZ = ZoneInfo("America/Sao_Paulo")
DIR = os.environ.get("STATE_DIRECTORY", "/var/lib/socialbot")
ESTADO = os.path.join(DIR, "estado.json")
DIAS = {"seg": 0, "ter": 1, "qua": 2, "qui": 3, "sex": 4, "sab": 5, "dom": 6}
AJUDA = ("Envie uma FOTO com a legenda do post. Se a legenda for longa, envie a foto "
         "sem legenda e depois o texto.\n\nNada é publicado sem você tocar num botão.\n\n"
         "/fila mostra os posts guardados\n/ajuda mostra esta mensagem")


class Falha(Exception):
    """Erro com mensagem segura para mostrar (sem chaves)."""


class Incerto(Falha):
    """Nao da para saber se a operacao foi concluida."""


def env(nome):
    v = os.environ.get(nome, "").strip()
    if not v:
        raise Falha(f"Falta {nome} na configuração")
    return v


def http(url, dados=None, cabecalhos=None, metodo=None, limite=40, servico="Serviço"):
    corpo, cab = None, {"User-Agent": "socialbot", **(cabecalhos or {})}
    if dados is not None:
        corpo = json.dumps(dados).encode()
        cab["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=corpo, headers=cab, method=metodo)
    try:
        with urllib.request.urlopen(req, timeout=limite) as r:
            return r.read()
    except urllib.error.HTTPError as e:
        try:
            d = json.loads(e.read())
            err = d.get("error")
            msg = (err.get("error_user_msg") or err.get("message")) if isinstance(err, dict) else None
            msg = msg or d.get("description") or d.get("message") or ""
        except Exception:
            msg = ""
        classe = Incerto if e.code >= 500 else Falha
        raise classe(f"{servico}: erro {e.code}. {msg}".strip()) from None
    except Exception as e:
        raise Incerto(f"{servico}: sem resposta ({type(e).__name__})") from None


def tg(metodo, limite=40, **dados):
    r = http(f"https://api.telegram.org/bot{env('TG_TOKEN')}/{metodo}", dados, limite=limite, servico="Telegram")
    return json.loads(r)["result"]


def ig(caminho, dados=None):
    r = http(f"{GRAPH}/{caminho}", dados, {"Authorization": f"Bearer {env('IG_TOKEN')}"}, servico="Instagram")
    return json.loads(r)


def gh(caminho, dados=None, metodo=None):
    r = http(f"https://api.github.com/repos/{env('GH_REPO')}{caminho}", dados,
             {"Authorization": f"Bearer {env('GH_TOKEN')}", "Accept": "application/vnd.github+json"},
             metodo, servico="GitHub")
    return json.loads(r)


def carregar():
    try:
        with open(ESTADO, encoding="utf-8") as f:
            return json.load(f)
    except FileNotFoundError:
        return {"offset": 0, "proximo": 1, "posts": {}, "ultimo_horario": ""}


def salvar(e):
    tmp = ESTADO + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(e, f, ensure_ascii=False, indent=1)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, ESTADO)


def avisar(texto, **extra):
    try:
        return tg("sendMessage", chat_id=int(env("TG_CHAT_ID")), text=texto[:4000], **extra)
    except Falha as f:
        print("Aviso não enviado:", f, flush=True)


def botoes(pid, na_fila=False):
    linha = [{"text": "✅ Publicar agora", "callback_data": f"pub:{pid}"}]
    if not na_fila:
        linha.append({"text": "📅 Pôr na fila", "callback_data": f"fila:{pid}"})
    return {"inline_keyboard": [linha, [{"text": "🗑 Descartar", "callback_data": f"del:{pid}"}]]}


def previa(pid, post):
    avisar(f"Post {pid}, legenda com {len(post['legenda'])} caracteres:\n\n{post['legenda']}\n\n"
           "O que faço com ele?", reply_markup=botoes(pid))


def validar(legenda):
    if len(legenda) > 2200:
        return f"A legenda tem {len(legenda)} caracteres e o Instagram aceita até 2.200."
    if legenda.count("#") > 30:
        return "O Instagram aceita no máximo 30 hashtags."


def receber(e, m):
    texto = (m.get("caption") or m.get("text") or "").strip()
    if m.get("photo"):
        if m.get("media_group_id"):
            return avisar("Ainda não publico carrossel. Envie uma foto por vez.")
        f = m["photo"][-1]
        prop = f["width"] / f["height"]
        if not 0.8 <= prop <= 1.91:
            return avisar(f"A imagem tem {f['width']}x{f['height']}, fora do formato aceito. "
                          "Use 1080x1350 (retrato) ou 1080x1080 (quadrado).")
        erro = validar(texto)
        if erro:
            return avisar(erro + " Envie a foto de novo.")
        pid = str(e["proximo"])
        e["proximo"] += 1
        e["posts"][pid] = {"foto": f["file_id"], "legenda": texto,
                           "estado": "pendente" if texto else "sem_legenda"}
        salvar(e)
        if texto:
            previa(pid, e["posts"][pid])
        else:
            avisar(f"Post {pid}: recebi a imagem. Agora envie a legenda.")
    elif m.get("document"):
        avisar("Envie como FOTO, não como arquivo.")
    elif texto == "/fila":
        itens = [(p, x) for p, x in e["posts"].items() if x["estado"] in ("pendente", "fila", "verificar")]
        if not itens:
            return avisar("Não há posts guardados.")
        nomes = {"pendente": "aguardando você", "fila": "na fila", "verificar": "confira no Instagram"}
        for p, x in itens:
            avisar(f"Post {p} ({nomes[x['estado']]}): {x['legenda'][:150]}",
                   reply_markup=botoes(p, x["estado"] == "fila"))
    elif texto and not texto.startswith("/"):
        espera = [p for p, x in e["posts"].items() if x["estado"] == "sem_legenda"]
        if not espera:
            return avisar(AJUDA)
        erro = validar(texto)
        if erro:
            return avisar(erro + " Envie o texto de novo.")
        post = e["posts"][espera[-1]]
        post.update(legenda=texto, estado="pendente")
        salvar(e)
        previa(espera[-1], post)
    else:
        avisar(AJUDA)


def publicar(e, pid):
    post = e["posts"][pid]
    try:
        if not post.get("url"):
            arq = tg("getFile", file_id=post["foto"])
            img = http(f"https://api.telegram.org/file/bot{env('TG_TOKEN')}/{arq['file_path']}", servico="Telegram")
            if img[:2] != b"\xff\xd8":
                raise Falha("A imagem não é JPEG. Envie de novo como foto.")
            nome = f"posts/{pid}-{int(time.time())}.jpg"
            r = gh(f"/contents/{nome}", {"message": f"Post {pid}", "content": base64.b64encode(img).decode()}, "PUT")
            url = r["content"]["download_url"]
            if "token=" in url:
                raise Falha("O repositório do GitHub está privado. Ele precisa ser público.")
            post["url"] = url
            salvar(e)
        cid = ig(f"{env('IG_USER_ID')}/media", {"image_url": post["url"], "caption": post["legenda"]})["id"]
        for _ in range(30):
            st = ig(f"{cid}?fields=status_code").get("status_code")
            if st == "FINISHED":
                break
            if st in ("ERROR", "EXPIRED"):
                raise Falha("O Instagram não conseguiu processar a imagem.")
            time.sleep(3)
        else:
            raise Falha("O Instagram demorou demais para processar a imagem.")
    except Falha as f:
        post["estado"] = "pendente"
        salvar(e)
        return avisar(f"Post {pid} NÃO foi publicado.\n{f}", reply_markup=botoes(pid))
    # Grava antes de publicar: se cair aqui, nunca repete sozinho.
    post["estado"] = "publicando"
    salvar(e)
    try:
        mid = ig(f"{env('IG_USER_ID')}/media_publish", {"creation_id": cid})["id"]
    except Incerto as f:
        post["estado"] = "verificar"
        salvar(e)
        return avisar(f"Post {pid}: não tenho certeza se saiu. {f}\nConfira no Instagram ANTES de tentar "
                      "de novo.", reply_markup=botoes(pid))
    except Falha as f:
        post["estado"] = "pendente"
        salvar(e)
        return avisar(f"Post {pid} NÃO foi publicado.\n{f}", reply_markup=botoes(pid))
    post.update(estado="publicado", quando=datetime.now(TZ).isoformat(timespec="minutes"))
    salvar(e)
    try:
        link = ig(f"{mid}?fields=permalink").get("permalink", "")
    except Falha:
        link = ""
    print(f"Post {pid} publicado", flush=True)
    avisar(f"✅ Post {pid} publicado! {link}")


def clicar(e, c):
    try:
        tg("answerCallbackQuery", callback_query_id=c["id"])
    except Falha:
        pass
    acao, _, pid = c.get("data", "").partition(":")
    post = e["posts"].get(pid)
    if not post or post["estado"] not in ("pendente", "fila", "verificar"):
        return avisar(f"O post {pid} já foi resolvido.")
    if acao == "pub":
        avisar(f"Publicando o post {pid}...")
        publicar(e, pid)
    elif acao == "fila":
        post["estado"] = "fila"
        salvar(e)
        avisar(f"Post {pid} aprovado e na fila. Horários: {horarios_texto()}.")
    elif acao == "del":
        post["estado"] = "descartado"
        salvar(e)
        avisar(f"Post {pid} descartado.")


def horarios_texto():
    return os.environ.get("HORARIOS") or "seg 12:00,qua 12:00,sex 12:00"


def ultimo_horario(agora):
    achados = []
    for item in horarios_texto().split(","):
        dia, hora = item.split()
        h, mi = map(int, hora.split(":"))
        d = agora - timedelta(days=(agora.weekday() - DIAS[dia.lower()]) % 7)
        d = d.replace(hour=h, minute=mi, second=0, microsecond=0)
        achados.append(d if d <= agora else d - timedelta(days=7))
    return max(achados)


def agendar(e, agora=None):
    agora = agora or datetime.now(TZ)
    h = ultimo_horario(agora)
    if e["ultimo_horario"] == h.isoformat():
        return
    e["ultimo_horario"] = h.isoformat()
    salvar(e)
    fila = [p for p, x in e["posts"].items() if x["estado"] == "fila"]
    if fila and agora - h < timedelta(hours=2):
        publicar(e, min(fila, key=int))


def tratar(e, u):
    dono = int(env("TG_CHAT_ID"))
    if "message" in u:
        m = u["message"]
        if m["chat"]["id"] == dono and m.get("from", {}).get("id") == dono:
            receber(e, m)
    elif "callback_query" in u and u["callback_query"]["from"]["id"] == dono:
        clicar(e, u["callback_query"])


def verificar():
    ok = True
    def ver_gh():
        r = gh("")
        if r.get("private"):
            raise Falha("o repositório está privado, precisa ser público")
        if not r.get("permissions", {}).get("push"):
            raise Falha("a chave não tem permissão de escrita (Contents: Read and write)")
        return r["full_name"]
    for nome, f in (("Instagram", lambda: ig(f"{env('IG_USER_ID')}?fields=username")["username"]),
                    ("Telegram", lambda: tg("getMe")["username"]), ("GitHub", ver_gh),
                    ("Horários", lambda: (ultimo_horario(datetime.now(TZ)), horarios_texto())[1])):
        try:
            print(f"  OK     {nome}: {f()}")
        except Exception as x:
            ok = False
            print(f"  FALHA  {nome}: {x if isinstance(x, Falha) else type(x).__name__}")
    return ok


def principal():
    e = carregar()
    for pid, x in e["posts"].items():
        if x["estado"] == "publicando":
            x["estado"] = "verificar"
            avisar(f"Post {pid}: o servidor parou no meio. Confira no Instagram antes de repetir.",
                   reply_markup=botoes(pid))
    salvar(e)
    print("Socialbot iniciado", flush=True)
    while True:
        try:
            agendar(e)
            ups = tg("getUpdates", limite=45, offset=e["offset"], timeout=25,
                     allowed_updates=["message", "callback_query"])
        except Falha as f:
            print(f, flush=True)
            time.sleep(15)
            continue
        for u in ups:
            e["offset"] = u["update_id"] + 1
            salvar(e)
            try:
                tratar(e, u)
            except Exception as x:
                print("Erro ao tratar mensagem:", type(x).__name__, flush=True)
                avisar("Tive um erro ao tratar essa mensagem. Use /fila para conferir.")


if __name__ == "__main__":
    if "--verificar" in sys.argv:
        sys.exit(0 if verificar() else 1)
    principal()
FIM_PY
chmod 644 /opt/socialbot/socialbot.py
cat > /etc/systemd/system/socialbot.service <<'FIM_UNIT'
[Unit]
Description=Socialbot (Telegram para Instagram)
Wants=network-online.target
After=network-online.target

[Service]
User=socialbot
Group=socialbot
EnvironmentFile=/etc/socialbot/socialbot.env
StateDirectory=socialbot
StateDirectoryMode=0750
ExecStart=/usr/bin/python3 /opt/socialbot/socialbot.py
Restart=always
RestartSec=15
MemoryMax=200M
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes

[Install]
WantedBy=multi-user.target
FIM_UNIT
systemctl daemon-reload
echo "Verificando as conexoes:"
if ( set -a; . "$ENVF"; set +a; exec setpriv --reuid=socialbot --regid=socialbot --clear-groups /usr/bin/python3 /opt/socialbot/socialbot.py --verificar ); then
  systemctl enable socialbot >/dev/null 2>&1
  systemctl restart socialbot
  sleep 3
  systemctl is-active --quiet socialbot && echo "Socialbot instalado e rodando." || { echo "O servico nao subiu:"; journalctl -u socialbot -n 15 --no-pager; exit 1; }
else
  echo "Algo falhou acima. O servico NAO foi iniciado."
  echo "Para trocar a chave do GitHub: sudo sed -i '/^GH_/d' $ENVF  e rode de novo."
  exit 1
fi

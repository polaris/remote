"""Generates .tours/remote.tour, the VS Code CodeTour version of docs/tour/tour.typ.

Each step is anchored by a pattern (an escaped piece of text on its line), so that it follows
the code when lines move. The line number is included as well, and checked against the
pattern here: an anchor that does not exist, or does not point at the first match, stops the
script.

Run from anywhere after changing the steps below:
    python3 docs/tour/codetour.py
"""
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path(__file__).resolve().parents[2]

SPECIAL = set("\\^$.|?*+()[]{}/")


def escape(text):
    return "".join("\\" + c if c in SPECIAL else c for c in text)


def line_of(path, anchor):
    lines = (ROOT / path).read_text().split("\n")
    for i, line in enumerate(lines):
        if anchor in line:
            return i + 1
    raise SystemExit(f"anchor not found in {path}: {anchor}")


def step(path, anchor, title, description):
    line = line_of(path, anchor)
    pattern = escape(anchor)
    # The pattern must find the same line in the file as a whole, as CodeTour searches it.
    text = (ROOT / path).read_text()
    match = re.search(pattern, text)
    assert match and text[: match.start()].count("\n") + 1 == line, (path, anchor)
    return {"file": path, "line": line, "pattern": pattern, "title": title, "description": description.strip()}


def text_step(title, description):
    return {"title": title, "description": description.strip()}


def run(test):
    return f'>> ./build/Debug/tests/remote_tests "{test}"'


steps = [
    text_step("Willkommen", """
# remote: Geführte Tour durch den Code

Diese Tour folgt einem Aufruf `add(1, 2)` von der Deklaration bis zum Ergebnis, in **27 Stationen** und fünf Etappen:

1. **Die Oberfläche** (Station 1–5): Deklaration, Registrierung, Aufruf
2. **Hinaus auf die Leitung** (6–11): Nachrichten, `transact`, Schreib-Queue
3. **Auf dem Server** (12–19): Lesen, Prüfen, Typlöschung, Handler
4. **Der Rückweg** (20–22): Antwort packen, zuordnen, umwandeln
5. **Die Ränder** (23–27): Wiederverbinden, Schließen, Stoppen, Fehlercodes, Tests

Jede Station sagt, **worauf du achten** sollst, und endet mit einer **Frage**. Die Antwort steht jeweils am Anfang der nächsten Station.

Dieselbe Tour gibt es als PDF mit Code-Auszügen und Routenbild (`docs/tour/tour.typ`). Ausführlich, mit Begründungen und Diagrammen, steht alles im Systemhandbuch (`docs/handbuch/handbuch.typ`). Beide baust du so:

>> typst compile --root . docs/tour/tour.typ && typst compile --root . docs/handbuch/handbuch.typ

Für die Vorschläge zum Ausprobieren brauchst du einen Debug-Build mit Tests (`build/Debug`, siehe README).
"""),

    # ---------------------------------------------------------------- Etappe I
    step("examples/kv_store/kv_api.h", "namespace kv {", "1 · Der Vertrag", """
**Etappe I: Die Oberfläche.** Was ein Nutzer von `remote` sieht: eine Deklaration, eine Registrierung, ein Aufruf.

Das Beispiel `kv_store` ist ein Schlüssel-Wert-Speicher, und diese Datei ist seine ganze Schnittstelle. Server und Client binden sie beide ein.

**Worauf achten**
- Eine Prozedur ist **Name plus Signatur**. Der Name geht über die Leitung, die Signatur prüft der Compiler auf beiden Seiten.
- Es gibt keine IDL und keinen Codegenerator. Die Header-Datei ist die IDL.
- `inline constexpr` ergibt ein Objekt, das in allen Übersetzungseinheiten dasselbe ist, ohne Verstoß gegen die ODR.

**Frage:** Was passiert, wenn der Server `kv.get` mit `int` statt `std::string` registriert, der Client aber diese Deklaration benutzt?

*Handbuch: Kapitel 1 „Ein vollständiges Beispiel“, Kapitel 11 „`inline constexpr` und `consteval`“.*
"""),
    step("include/remote/procedure.h", "class procedure<Result(Args...)> {", "2 · procedure: Name und Signatur im Typ", """
*Antwort zu 1:* Der Client packt einen String, der Server kann ihn nicht in `int` umwandeln: `convert_arguments` wirft, der Aufruf endet mit `invalid_arguments`. Der Compiler merkt es nicht, weil die Seiten verschiedene Deklarationen benutzen. Genau das verhindert die gemeinsame Header-Datei.

---

**Worauf achten**
- Das Primärtemplate `procedure<Signature>` ist nur deklariert. Die partielle Spezialisierung `procedure<Result(Args...)>` zerlegt den Funktionstyp in Ergebnis und Argumente.
- `operator()` **serialisiert sofort**: `pack_array(sizeof...(Args))`, dann ein Faltausdruck `(packer.pack(args), ...)`.
- Der Konstruktor ist `consteval`. Der Name ist ein `string_view` ohne Kopie, und `consteval` erzwingt, dass er auf ein Literal mit statischer Lebensdauer zeigt.

**Ausprobieren:** `std::string n = "add"; remote::procedure<int(int, int)> p{n};` kompiliert nicht.

**Frage:** Warum serialisiert `operator()` die Argumente sofort, statt sie zu speichern und erst beim Senden zu packen?

*Handbuch: Kapitel 4 „Nachrichten packen“, Kapitel 11, Kapitel 13 (Entscheidungen).*
"""),
    step("include/remote/procedure.h", "class invocation {", "3 · invocation: ein fertig gepackter Aufruf", """
*Antwort zu 2:* Danach müssen die Argumente nicht mehr leben. Temporäre und Referenzen sind längst weg, wenn der asynchrone Aufruf läuft, der `sbuffer` gehört dem Aufruf. Außerdem passiert die Arbeit auf dem Thread des Aufrufers und nicht auf dem gemeinsamen Strand des Clients.

---

**Worauf achten**
- Eine `invocation` enthält Name, gepackte Parameter und optional eine Zeitgrenze. `Result` existiert nur im Typ und sagt `async_call`, wohin umgewandelt wird.
- `with_timeout` ist `&&`-qualifiziert: Es geht nur auf einem Rvalue, etwa `kv::get("x").with_timeout(100ms)`, und verschiebt den Puffer, statt ihn zu kopieren.

**Frage:** Warum wäre ein `with_timeout` ohne `&&`, das `*this` verändert und eine Referenz zurückgibt, schlechter?

*Handbuch: Kapitel 6 „Fristen“, Kapitel 11 „Member mit Referenz-Qualifizierer“.*
"""),
    step("examples/kv_store/kv_server.cpp", "kv_store store{", "4 · Der Server des Beispiels", """
*Antwort zu 3:* Bei `kv::get("x").with_timeout(…)` gäbe es eine Referenz auf ein Temporäres. Im selben Ausdruck geht das gut, aber man speichert sie leicht in eine baumelnde Referenz. Mit `&&` entsteht ein neues Objekt. Das ist sicher und kostet nichts.

---

**Worauf achten**
- Handler sind Lambdas. `put` liefert einen Wert, `get` ein `awaitable`. Der Server erkennt beides am Rückgabetyp (Station 18).
- Alle Prozeduren kommen **vor** `start()`. Danach ändert sich die Tabelle nie, und deshalb lesen viele Threads sie ohne Sperre.
- Der `io_context` läuft weiter unten auf mehreren Threads. Den gemeinsamen Speicher schützt ein eigener Strand (nächster Schritt).

**Frage:** Die Handler zweier Verbindungen können gleichzeitig laufen. Warum braucht `kv_store` trotzdem keinen Mutex?
"""),
    step("examples/kv_store/kv_store.h", "boost::asio::awaitable<void> put(", "4b · kv_store: Zustand auf einem Strand", """
Jede Methode springt mit `co_spawn(strand_, …, use_awaitable)` auf den Strand des Speichers und danach zurück. Verschiedene Verbindungen laufen auf verschiedenen Strands. Ohne diesen Strand würden ihre Handler gleichzeitig auf die `std::map` zugreifen.

*Handbuch: Kapitel 8 „Gemeinsamer Zustand in Handlern“.*
"""),
    step("include/remote/client.h", "auto client::async_call(", "5 · client::async_call: der Einstieg", """
*Antwort zu 4:* Jede Methode fasst die Map nur auf dem Strand des Speichers an. Der Strand führt nie zwei Handler gleichzeitig aus, er ist die Sperre.

---

**Worauf achten**
- **Auf dem Thread des Aufrufers** passiert noch: msgid ziehen (atomar), Anfrage packen, Coroutine `call<Result>` erzeugen. Erst `co_spawn` bringt die Arbeit auf den Strand.
- `impl_` geht als `shared_ptr` **per Wert** in die Coroutine. Der Aufruf hält `client_impl` am Leben, auch wenn der `client` zerstört wird.
- Rückgabetyp `auto`: Was herauskommt, hängt vom Completion Token ab (`awaitable`, `future`, nichts bei Callbacks).

**Vorsicht:** `call()` (ein paar Zeilen weiter) ist `async_call` mit `use_future` und `get()`. Auf dem einzigen Thread des `io_context` wartet es für immer.

**Frage:** Warum zieht `async_call` die msgid auf dem Thread des Aufrufers, und warum genügt `memory_order_relaxed`?

*Handbuch: Kapitel 2 „Completion Tokens“, Kapitel 3 „Griff und Implementierung“, Kapitel 6 „Nachrichten-IDs“.*
"""),

    # ---------------------------------------------------------------- Etappe II
    step("include/remote/detail/protocol.h", "struct request {", "6 · Die drei Nachrichten", """
*Antwort zu 5:* Die msgid wird zum Packen gebraucht, und das Packen soll beim Aufrufer passieren, nicht auf dem Strand. Ein Atomic macht das ohne Sperre möglich. `relaxed` genügt, weil nur die Eindeutigkeit zählt, und `fetch_add` ist auch dann atomar.

---

**Etappe II: Hinaus auf die Leitung.** Erst das Format, dann der Weg der Anfrage bis zum Socket.

**Worauf achten**
- msgpack-rpc kennt drei Nachrichten: `[0, msgid, method, params]`, `[1, msgid, error, result]`, `[2, method, params]`. Hier werden sie zu drei Structs und einem `std::variant`.
- Die Felder sind **Sichten** in die Zone des `object_handle` (Kommentar darüber). Sie gelten nur, solange das Handle lebt.
- Die Structs sind trivial kopierbar: Eine Kopie kopiert nur Zeiger und Längen.

**Frage:** Was ginge schief, wenn der Server das `object_handle` einer Anfrage zerstört, bevor ihr Handler fertig ist?

*Handbuch: Kapitel 2 „msgpack“, „msgpack-rpc“; Kapitel 9 „Der Speicher von msgpack“.*
"""),
    step("src/protocol.cpp", "msgpack::sbuffer pack_request(", "7 · pack_request: Bytes aneinanderhängen", """
*Antwort zu 6:* Die Zone würde freigegeben, `req.method` und `req.params` zeigten auf freien Speicher: use-after-free. Darum bekommt `handle_request` das Handle als Parameter.

---

**Worauf achten**
- Die Parameter sind schon ein fertiges msgpack-Array. msgpack-Werte begrenzen sich selbst, also werden ihre Bytes einfach mit `buffer.write` angehängt.
- `pack_array(4)` kündigt vier Elemente an, drei packt der Packer, das vierte kommt aus dem Puffer.

**Frage:** Wie viele Bytes hat `add(1, 2)` mit msgid 0, und wie sehen sie aus?

*Handbuch: Kapitel 4 „Ein Aufruf Byte für Byte“.*
"""),
    step("src/client.cpp", "struct client_impl::pending_call {", "8 · pending_call: der Treffpunkt", """
*Antwort zu 7:* Zehn Bytes: `94` (Array, 4) · `00` (Anfrage) · `00` (msgid 0) · `a3 61 64 64` („add“) · `92 01 02` (Argumente 1, 2).

---

**Worauf achten**
- Hier treffen sich der wartende Aufruf und die Leseschleife: Die Schleife legt Ergebnis oder Fehler ab und weckt den Aufruf.
- Das Wecken übernimmt ein `steady_timer`. Er läuft zur Frist ab, `cancel()` weckt vorzeitig. `done` sagt danach, **warum** der Aufruf aufgewacht ist.
- `response` hält das ganze Handle, `result` zeigt in seine Zone.
- `conn` ist ein roher Zeiger, der nur verglichen wird (Station 23).

**Frage:** Welche Alternativen zum Timer als Signal gibt es, und warum ist der Timer hier die einfachste?

*Handbuch: Kapitel 6 „Der Timer als Signal“.*
"""),
    step("src/client.cpp", "boost::asio::awaitable<msgpack::object_handle> client_impl::transact(", "9 · transact: eintragen, senden, warten", """
*Antwort zu 8:* `experimental::channel`, eine Promise oder ein eigener Completion Handler in der Tabelle. Der Timer bringt die Frist mit, und der Abbruch durch den Aufrufer erreicht `async_wait` über den Cancellation Slot von selbst. Alles kommt an einem Wartepunkt zusammen.

---

Die wichtigste Funktion des Clients. Erkläre sie Zeile für Zeile.

**Worauf achten**
- Der `pending_call` ist eine **lokale Variable** im Coroutine-Frame. Die Tabelle bekommt nur seine Adresse.
- `scope_exit` trägt ihn auf **jedem** Weg aus: Ergebnis, Ausnahme, Abbruch oder zerstörter Frame.
- Nach dem Aufwachen entscheidet `done`, nicht `ec`: gesetzt heißt Antwort oder Verbindungsende. Sonst Frist (`ec` leer) oder Abbruch (`ec` gesetzt).
- Alles läuft auf dem Strand. Zwischen `emplace` und `co_await` kommt niemand dazwischen.

**Ausprobieren:** Setze Haltepunkte auf `async_wait` hier und auf `call.complete()` in `receive_responses`, dann:

""" + run("calls return the result of the handler") + """

**Frage:** Frist läuft ab und im selben Moment kommt die Antwort: Was bekommt der Aufrufer, und warum ist das korrekt?

*Handbuch: Kapitel 6 „`transact`: senden und warten“, „Der Timer als Signal“; Kapitel 9 „Der Zeiger auf `pending_call`“.*
"""),
    step("src/client.cpp", "std::chrono::steady_clock::time_point deadline_after(", "10 · deadline_after: Zeit ohne Überlauf", """
*Antwort zu 9:* Die Antwort, sofern sie vor dem Fortsetzen eingetragen wurde. Der Timer-Handler steht dann vielleicht schon mit „Erfolg“ in der Warteschlange, aber `complete()` hat `done` gesetzt, und `transact` prüft `done` zuerst. Eine vorhandene Antwort als Zeitüberschreitung zu melden wäre falsch.

---

**Worauf achten**
- Null oder negativ heißt „keine Frist“, also `time_point::max()`.
- `now + timeout` kann überlaufen (`steady_clock` zählt in Nanosekunden). Deshalb wird in Millisekunden verglichen.
- Die Frist der `invocation` hat Vorrang vor `options::call_timeout` (`value_or` in `transact`).

**Frage:** Warum vergleicht der Code mit `max() - now`, statt `now + timeout` zu rechnen und auf Überlauf zu prüfen?

*Handbuch: Kapitel 6 „Fristen“, Kapitel 11 „Überlauf bei `std::chrono`“.*
"""),
    step("src/connection.cpp", "void connection::send(", "11 · send: die Schreib-Queue", """
*Antwort zu 10:* Schon die Umwandlung von `timeout` in Nanosekunden kann überlaufen, und das ist bei vorzeichenbehafteten Ganzzahlen undefiniertes Verhalten. Hinterher prüfen geht nicht. Der Vergleich in Millisekunden rechnet nur mit Werten, die sicher passen.

---

**Worauf achten**
- Auf einem Socket darf nur ein `async_write` gleichzeitig laufen. Die Queue reiht alle weiteren ein.
- `size() == 1` nach dem Einfügen heißt: Niemand schreibt gerade, also selbst anfangen.
"""),
    step("src/connection.cpp", "void connection::write_next()", "11b · write_next", """
**Worauf achten**
- Die laufende Nachricht **bleibt vorne in der Queue**, bis sie geschrieben ist. Das hält ihren Puffer am Leben und signalisiert `send()`, dass geschrieben wird.
- Der Handler hält die Verbindung per `shared_from_this()` am Leben.
- Ein Schreibfehler leert die Queue und schließt. Melden tut ihn die Leseschleife.

**Frage:** Warum dürfen auf dem Server viele Handler-Coroutinen `send()` aufrufen, ohne sich abzustimmen?

*Handbuch: Kapitel 5 „Nachrichten senden“.*
"""),

    # ---------------------------------------------------------------- Etappe III
    step("src/connection.cpp", "connection::connection(", "12 · Die Verbindung entsteht", """
*Antwort zu 11:* Alle Handler einer Verbindung laufen auf deren Strand. `send()` wird also nie gleichzeitig aufgerufen, die Queue braucht keine Sperre.

---

**Etappe III: Auf dem Server.**

Der Unpacker bekommt eine Funktion, die über Referenzen entscheidet (`reference_large_payloads`), und Grenzen (`limits_for`). Beide stehen weiter oben in der Datei.

**Worauf achten**
- `TCP_NODELAY`: Kleine Anfragen gehen sofort hinaus, ohne auf den Nagle-Algorithmus zu warten.
- Die Grenzen werden einmal pro Verbindung aus den `options` berechnet.
"""),
    step("src/connection.cpp", "bool reference_large_payloads(", "12b · Referenzen in den Lesepuffer", """
**Worauf achten**
- Werte ab 64 KiB bleiben im Lesepuffer, die Zone hält den Puffer fest. Kleinere werden kopiert, damit eine kleine Anfrage keinen 64-KiB-Puffer festhält.
- **Vorsicht:** msgpack prüft die str/bin/ext-Grenzen nur bei kopierten Werten. Referenzierte bremst die Byte-Zählung in `receive()`.

*Handbuch: Kapitel 5 „Referenzen in den Lesepuffer“; Fund F13 in Kapitel 13.*
"""),
    step("src/connection.cpp", "msgpack::unpack_limit limits_for(", "12c · Grenzen gegen Speicherangriffe", """
**Worauf achten**
- msgpack reserviert Speicher für alle Elemente, sobald es den Kopf eines Arrays liest. Ohne Grenze könnten fünf Bytes Gigabytes anfordern.
- `max_elements` wird nach unten auf `min_elements` (4) begrenzt.

**Frage:** Warum ist `max_elements` nach unten auf 4 begrenzt?

""" + run("max_elements below the size of a message is treated as 4") + """

*Handbuch: Kapitel 5 „Grenzen“.*
"""),
    step("src/connection.cpp", "connection::receive()", "13 · receive: Nachrichten aus dem Bytestrom", """
*Antwort zu 12:* Schon eine msgpack-rpc-Nachricht ist ein Array mit vier Elementen. Eine kleinere Grenze würde jede Anfrage und Antwort ablehnen.

---

**Worauf achten**
- **Erst parsen, dann lesen:** Ein Lesevorgang kann mehrere Nachrichten enthalten (Pipelining).
- **Bytes zählen:** `message_size_` sammelt über mehrere Lesevorgänge, `pending` addiert, was der Unpacker noch zurückhält.
- **Fehler übersetzen:** `size_overflow` → `message_too_large`, sonst `protocol_error`. Die Reihenfolge der `catch`-Blöcke zählt, weil `size_overflow` von `unpack_error` erbt.
- `reserve_buffer` / `buffer_consumed`: Der Socket liest direkt in den Puffer des Unpackers.

**Ausprobieren:** Vertausche die `catch`-Blöcke. Clang warnt, dass der zweite Handler nie erreicht wird. Ohne `-Werror` schlägt dann dieser Test fehl:

""" + run("clients reject oversized responses") + """

**Frage:** Ein Angreifer schickt den Kopf eines 4-GiB-Strings und dann tröpfchenweise Daten. Wann und wodurch wird die Verbindung geschlossen?

*Handbuch: Kapitel 5 „Nachrichten lesen: `receive()`“.*
"""),
    step("src/protocol.cpp", "message parse_message(", "14 · parse_message: Prüfen und Zerlegen", """
*Antwort zu 13:* Der Kopf allein schadet nicht: Der String wird referenziert, msgpack prüft seine Grenze nicht. `receive()` zählt aber die verbrauchten plus die wartenden Bytes und wirft `message_too_large`, sobald `max_message_size` überschritten ist. Das passiert nach höchstens `max_message_size` Bytes, nicht nach 4 GiB.

---

**Worauf achten**
- Jede Nachricht wird vollständig geprüft, bevor sie jemand benutzt. Ein Fehler ist immer `protocol_error`.
- Benannte Initialisierer (`.msgid = …`) seit C++20.
- `parse_method` (oben) kopiert den Namen nicht, er ist eine View in die Nachricht.

**Frage:** Was passiert mit einer Antwort-Nachricht (Typ 1), die beim Server ankommt?

*Handbuch: Kapitel 4 „Nachrichten zerlegen“.*
"""),
    step("src/server.cpp", "static boost::asio::awaitable<void> accept(", "15 · accept: ein Strand je Verbindung", """
*Antwort zu 14:* `parse_message` akzeptiert sie, `serve` findet weder `request` noch `notification` und ignoriert sie. Die Verbindung bleibt offen.

---

**Worauf achten**
- Jeder Socket bekommt **seinen eigenen Strand** (`make_strand(self->executor_)`). Verschiedene Verbindungen laufen parallel.
- Schlägt `accept` fehl (meist keine Dateideskriptoren mehr), wartet die Schleife 100 ms.
- `stopped_` wird unter dem Mutex geprüft. Das schließt das Rennen mit `stop()`.
- `connections_` hält `weak_ptr`: Der Server besitzt seine Verbindungen nicht.

**Frage:** Warum braucht der Server einen Mutex, der Client aber nicht?

*Handbuch: Kapitel 7 „Verbindungen annehmen“, Kapitel 8 „Wer berührt was“.*
"""),
    step("src/server.cpp", "static boost::asio::awaitable<void> serve(", "16 · serve: die Leseschleife des Servers", """
*Antwort zu 15:* Der Client hat seinen ganzen Zustand auf einem Strand. Die Verbindungsliste des Servers gehört zu keinem einzelnen Strand: Coroutinen auf vielen Strands tragen sich ein und aus, und `stop()` kommt von beliebigen Threads.

---

**Worauf achten**
- Jede Anfrage bekommt **ihre eigene Coroutine**. Ein wartender Handler hält die nächsten nicht auf, Antworten können sich überholen.
- `*req` wird kopiert, `handle` verschoben. Das bewegt nur den Zeiger auf die Zone, die Views bleiben gültig.
- Endet die Schleife, wird die Verbindung geschlossen und ausgetragen. Antworten noch laufender Handler verwirft `send()`.

**Frage:** Welche Garantie über die Reihenfolge gibt der Server bei zwei Anfragen auf derselben Verbindung?

""" + run("responses of asynchronous handlers arrive as they complete") + """

*Handbuch: Kapitel 7 „Die Leseschleife“.*
"""),
    step("include/remote/server.h", "void server::add_procedure(", "17 · add_procedure: die Typlöschung", """
*Antwort zu 16:* Keine über die Reihenfolge der Antworten. Garantiert ist nur, dass Handler derselben Verbindung nicht gleichzeitig laufen (ein Strand). Die Zuordnung macht die msgid.

---

Aus vielen Handler-Typen wird ein einziger: `procedure_handler` (weiter oben), eine `std::function` von msgpack-Parametern auf `awaitable<sbuffer>`.

**Worauf achten**
- Die `static_assert`s prüfen zur Übersetzungszeit, ob der Handler zur Signatur passt.
- `std::decay_t<Args>`: Aus `const std::string &` wird `std::string`, die Argumente gehören dem Tupel.
- `std::make_shared<Handler>`: `std::function` verlangt kopierbare Funktionsobjekte, das Lambda mit `shared_ptr` ist es immer.
- `awaitable_value<…>::type` braucht in C++20 kein `typename`.

**Frage:** Wo genau geht die Typinformation verloren, und was weiß `server_impl` danach noch?

*Handbuch: Kapitel 7 „Prozeduren registrieren: die Typlöschung“.*
"""),
    step("include/remote/server.h", "Tuple convert_arguments(", "18 · convert_arguments und invoke", """
*Antwort zu 17:* Im Lambda, das an `add_handler` geht. Es kennt den Handler-Typ, wird aber als `procedure_handler` gespeichert. `server_impl` kennt danach nur Name und Funktion. Der Rest steckt im erzeugten Code des Lambdas.

---

**Worauf achten**
- Erst die Anzahl, dann die Typen prüfen. Beide Fehler werden zu `invalid_arguments` (Code 5).
- Die Umwandlung passiert **eifrig** im Lambda aus Station 17, bevor `invoke` aufgerufen wird. Argumentfehler werden nie mit Handlerfehlern verwechselt.
- `invoke` (weiter unten) unterscheidet mit `if constexpr` vier Fälle: `void` oder nicht, synchron oder `awaitable`. `is_awaitable` (oben) ist Primärtemplate plus partielle Spezialisierung.

**Frage:** Warum nimmt `invoke` den Handler als `shared_ptr` und das Tupel per Wert statt per Referenz?

*Handbuch: Kapitel 7 (vier Fälle), Kapitel 11 „`if constexpr`“.*
"""),
    step("src/server.cpp", "static boost::asio::awaitable<void> handle_request(", "19 · handle_request: ausführen und antworten", """
*Antwort zu 18:* `invoke` ist eine Coroutine, deren Frame den erzeugenden Aufruf überlebt. Referenzen könnten baumeln. Per Wert bzw. als `shared_ptr` gehört beides dem Frame.

---

**Worauf achten**
- `handle` wird nie benutzt, es hält nur die Zone am Leben (`[[maybe_unused]]`).
- `handlers_.find(req.method)` sucht mit einem `string_view` in einer Map mit `std::string`-Schlüsseln. Das geht dank **heterogener Suche** mit `transparent_string_hash` (oben in der Datei) und `std::equal_to<>`.
- Jeder Weg endet mit genau einer Antwort: Ergebnis, `unknown_procedure`, `invalid_arguments` oder `procedure_failed`.

**Frage:** Was ist der Unterschied zwischen `it->second(req.params)` und dem `co_await` darunter? Wann läuft der Handler wirklich?

*Handbuch: Kapitel 7 „Eine Anfrage ausführen“, Kapitel 11 „Heterogene Suche“.*
"""),

    # ---------------------------------------------------------------- Etappe IV
    step("src/protocol.cpp", "msgpack::sbuffer pack_error(", "20 · Antworten und Fehlerobjekte packen", """
*Antwort zu 19:* `it->second(...)` wandelt die Argumente um (eifrig, ggf. `invalid_arguments`) und erzeugt das `awaitable`. Das ist lazy: Der Handler läuft erst bei `co_await`, und von dort kommen auch seine Ausnahmen.

---

**Etappe IV: Der Rückweg.**

**Worauf achten**
- Erfolg (`pack_result`, darüber): `[1, msgid, nil, result]`, das Ergebnis wird angehängt.
- Fehler: `[1, msgid, [code, message], nil]`. Das Fehlerobjekt legt `remote` fest, die Spezifikation lässt es offen.
- Die Codes 4, 5 und 6 gehören zum Format auf der Leitung.

**Frage:** Welche Codes aus `remote::error` können über die Leitung gehen, welche entstehen nur lokal?

*Handbuch: Kapitel 4 „Fehler auf der Leitung“, Kapitel 10 „Die Fehlercodes“.*
"""),
    step("src/client.cpp", "boost::asio::awaitable<void> client_impl::receive_responses(", "21 · receive_responses: die Leseschleife des Clients", """
*Antwort zu 20:* Über die Leitung: `unknown_procedure` (4), `invalid_arguments` (5), `procedure_failed` (6). Nur lokal: `not_connected`, `protocol_error`, `message_too_large`, `invalid_result`, `timed_out`, `msgid_in_use`.

---

**Worauf achten**
- msgid nicht in der Tabelle: Der Aufruf wurde abgebrochen oder ist abgelaufen, die späte Antwort wird verworfen.
- Bei Erfolg wandert das ganze Handle in den `pending_call`.
- `complete()` setzt nur `done` und bricht den Timer ab. Der Wartende läuft erst weiter, wenn diese Schleife den Strand freigibt.
- Am Ende: schließen, `connection_` nur zurücksetzen, wenn es noch dieselbe ist, alle Aufrufe auf dieser Verbindung scheitern lassen.

**Frage:** Warum die Prüfung `self->connection_ == conn` vor dem Zurücksetzen?

*Handbuch: Kapitel 6 „Antworten empfangen“.*
"""),
    step("include/remote/client.h", "boost::asio::awaitable<Result> client_impl::call(", "22 · call<Result>: das Ergebnis", """
*Antwort zu 21:* Inzwischen kann schon eine neue Verbindung da sein (`attach` schließt die alte, deren Schleife endet erst danach). Ohne Prüfung würde die alte Schleife die neue Verbindung zurücksetzen.

---

`transact` liefert ein Handle aus Ergebnisobjekt und Zone der Antwort. `call<Result>` wandelt es in den deklarierten Typ um. Passt der Server nicht zur Deklaration, scheitert der Aufruf mit `invalid_result`.

""" + run("results that do not match the declared type are reported") + """
"""),
    step("src/protocol.cpp", "std::exception_ptr make_exception(", "22b · make_exception: Fehler vom Server", """
**Worauf achten**
- Nur die Codes 4 bis 6 werden übernommen, alles andere wird `procedure_failed` mit dem gesendeten Text. Ein fremder Server kann keine lokalen Codes wie `timed_out` vortäuschen.
- Ein bloßer String (andere Implementierungen) wird auch verstanden.
- Die Ausnahme ist immer `system_error`. `co_spawn` reicht sie an das Token weiter.

**Frage:** Wie prüft ein Aufrufer, ob ein Aufruf an einer unbekannten Prozedur gescheitert ist?

*Handbuch: Kapitel 10 „Wie ein Fehler beim Aufrufer ankommt“.*
"""),

    # ---------------------------------------------------------------- Etappe V
    step("src/client.cpp", "void client_impl::attach(", "23 · Wiederverbinden", """
*Antwort zu 22:* `catch (const boost::system::system_error &e)` und `e.code() == remote::error::unknown_procedure`. `e.what()` enthält die Meldung des Servers.

---

**Etappe V: Die Ränder.**

**Worauf achten**
- `attach` schließt eine alte Verbindung und startet für die neue eine eigene Leseschleife. Die alte Schleife lässt die Aufrufe auf der alten Verbindung scheitern.
"""),
    step("src/client.cpp", "void client_impl::fail_pending_calls(", "23b · fail_pending_calls", """
**Worauf achten**
- Gefiltert wird nach `conn`. Aufrufe auf der neuen Verbindung bleiben unberührt.
- Die Schleife ist sicher, obwohl jeder geweckte Aufruf sich selbst austrägt: Geweckte Coroutinen laufen erst, wenn die Schleife fertig ist.

**Frage:** Was wäre falsch, wenn `complete()` die wartende Coroutine sofort fortsetzen würde?

*Handbuch: Kapitel 8 „Schleife über die Tabelle, während Coroutinen sich austragen“.*
"""),
    step("src/client.cpp", "void client_impl::close()", "24 · Schließen und zerstören", """
*Antwort zu 23:* Die Coroutine würde sich mitten in der Schleife aus `pending_calls_` austragen und den Iterator ungültig machen. So setzt Asio sie später über die Warteschlange des Strands fort.

---

**Worauf achten**
- `notify` (darüber) und `close` darf man von jedem Thread aufrufen. Sie **schicken** ihre Arbeit mit `dispatch` auf den Strand.
- Das Lambda hält `client_impl` per `shared_from_this()` am Leben.
- Der Destruktor des `client` (weiter unten) schließt nur und darf nicht werfen.

**Frage:** Der Nutzer zerstört den `client`, während ein Aufruf wartet. Welche Objekte leben noch, wer hält sie, und wie endet der Aufruf?

""" + run("closing the client fails pending calls") + """

*Handbuch: Kapitel 9 „Wenn der Nutzer seinen Griff zerstört“.*
"""),
    step("src/server.cpp", "void stop() {", "25 · Den Server stoppen", """
*Antwort zu 24:* `client_impl` lebt weiter, gehalten von den Coroutinen (`self`). Die Verbindung hält die Leseschleife. `close()` kam per `dispatch`, die Leseschleife bemerkt es und lässt den Aufruf mit `operation_aborted` scheitern. Danach fällt der letzte `shared_ptr`.

---

**Worauf achten**
- Der Acceptor wird auf seinem Strand geschlossen, jede Verbindung auf ihrem.
- `weak_ptr::lock()` überspringt Verbindungen, die gerade enden. `stopped_` unter dem Mutex lässt keine neue durchrutschen.

**Frage:** Was bekommt ein Client, dessen Aufruf gerade auf dem Server läuft, wenn der Server gestoppt wird?

*Handbuch: Kapitel 7 „Stoppen“.*
"""),
    step("include/remote/error.h", "enum class error {", "26 · Fehlercodes", """
*Antwort zu 25:* Die Verbindung wird geschlossen, die Antwort des Handlers verwirft `send()`. Der Client sieht das Verbindungsende, der Aufruf scheitert mit einem Transportfehler wie `eof` oder `connection_reset`.

---

**Worauf achten**
- Die Spezialisierung von `is_error_code_enum` (unten) erlaubt die Umwandlung in `error_code`. `make_error_code` findet Boost per ADL.
- Dadurch funktionieren `ec == remote::error::timed_out` und `throw system_error{error::not_connected}`.
- Die Kategorie in `src/error.cpp` ist ein funktionslokales `static`.

**Frage:** Warum muss `error_category()` immer dasselbe Objekt zurückgeben?

*Handbuch: Kapitel 10 „Die Fehlercodes“, Kapitel 11 „`error_category` und ADL“.*
"""),
    step("tests/test_client_server.cpp", "T run(asio::awaitable<T> task) {", "27 · Die Tests als Werkzeug", """
*Antwort zu 26:* `error_code` vergleicht Kategorien über ihre Adresse. Zwei Kategorie-Objekte machen gleiche Codes ungleich.

---

Fast jeder Test läuft über `run()`: Coroutine starten, `io_context` auf dem Test-Thread betreiben, bis sie fertig ist, nach zehn Sekunden abbrechen statt hängen.

**Frage:** Warum betreiben die Tests den `io_context` auf dem Test-Thread selbst statt in einem Hintergrund-Thread?
"""),
    step("tests/test_client_server.cpp", "late responses to cancelled calls are discarded", "27b · Abbruch und späte Antworten", """
**Worauf achten**
- `operator||` wartet auf das erste Ereignis und bricht das andere ab. Der Abbruch erreicht über den Cancellation Slot das `async_wait` in `transact`.
- Die späte Antwort auf den abgebrochenen Aufruf kommt an, während der zweite wartet. Die Leseschleife findet ihre msgid nicht und verwirft sie.

**Ausprobieren:** Entferne die `scope_exit`-Zeile in `transact` und starte diesen Test im ASan-Build. ASan meldet heap-use-after-free. Danach wiederherstellen.

>> ./build/asan/tests/remote_tests "late responses to cancelled calls are discarded"

*Handbuch: Kapitel 12 „Die Teststrategie“.*
"""),
    text_step("Prüfe dich selbst", """
*Antwort zu 27:* Deterministisch und leicht zu debuggen: ein Thread, `run()` kehrt erst mit dem Ergebnis zurück. Mehrere Threads testet ein eigener Test („blocking calls can be made from many threads“).

---

# Prüfe dich selbst

Ohne Blick in den Code:

1. **Weg eines Aufrufs:** `co_await client.async_call(add(1, 2))` von der Deklaration bis zum Ergebnis, mit Strand und Besitzer an jeder Stelle.
2. **Zuordnung:** Wie findet eine Antwort ihren Aufrufer, und was passiert, wenn er nicht mehr wartet?
3. **Vier Arten aufzuwachen:** Antwort, Frist, Abbruch, Verbindungsende. Warum entscheidet `done`?
4. **Nebenläufigkeit:** Warum genau ein Mutex, und was schützen die Strands?
5. **Lebensdauer:** Warum `self` als `shared_ptr` per Wert? Was hält die Zone einer Anfrage am Leben?
6. **Typen:** Wie kommt ein beliebiger Handler in eine `std::function`? Wo prüft der Compiler, wo kann es zur Laufzeit scheitern?
7. **Robustheit:** Welche drei Grenzen schützen den Server, und wo greift jede?
8. **Entscheidungen:** Drei Entscheidungen aus Kapitel 13 des Handbuchs, mit Begründung und verworfener Alternative.
"""),
]

tour = {
    "$schema": "https://aka.ms/codetour-schema",
    "title": "remote: Geführte Tour durch den Code",
    "description": "Ein Aufruf add(1, 2) von der Deklaration bis zum Ergebnis, in 27 Stationen. Begleitet docs/tour/tour.typ und das Systemhandbuch.",
    "isPrimary": True,
    "steps": steps,
}

out = ROOT / ".tours" / "remote.tour"
out.parent.mkdir(exist_ok=True)
out.write_text(json.dumps(tour, ensure_ascii=False, indent=2) + "\n")
print(f"{out}: {len(steps)} steps")

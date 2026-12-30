// Guided tour through the code of remote: stations in reading order, each with an excerpt of
// the real source, what to look for, and a question. Build from the repository root:
//     typst compile --root . docs/tour/tour.typ
// The systematic description is the handbook, docs/handbuch/handbuch.typ.

#import "../vorlage.typ": *

#show: dokument.with(
  titel: "remote",
  untertitel: "Geführte Tour durch den Code",
  autor: "Jan Deinhard",
  datum: "Dezember 2026",
  stand: "Stand: Version 0.3.0",
)

// Stages are numbered in their titles, stations in theirs.
#set heading(numbering: none)

// ---------------------------------------------------------------------------------------------
// Building blocks of a station.

// What to look for in the excerpt.
#let achten(..punkte) = block(
  fill: rgb("#fffaf0"),
  stroke: (left: 3pt + farbe.protokoll),
  inset: (x: 10pt, y: 8pt),
  width: 100%,
  breakable: false,
)[
  *Worauf achten*
  #list(..punkte)
]

// Something to try in the code or the debugger.
#let probieren(body) = block(
  fill: rgb("#f7f5ff"),
  stroke: (left: 3pt + farbe.api),
  inset: (x: 10pt, y: 8pt),
  width: 100%,
  breakable: false,
)[*Ausprobieren:* #body]

// A question about the station; its answer is in the appendix.
#let frage(n, body) = block(
  fill: farbe.hinter,
  inset: (x: 10pt, y: 8pt),
  radius: 3pt,
  width: 100%,
  breakable: false,
)[*Frage:* #body #h(1fr) #link(label("t-antwort-" + str(n)))[#text(size: 9pt, fill: farbe.client)[→ Antwort]]]

// Where the station is described in the handbook. The handbook is a separate document, so
// the reference is plain text.
#let handbuch(body) = block(above: 0.6em, text(size: 9pt, fill: luma(80))[*Im Handbuch:* #body])

// Where the station is in the code; kept on the page of the excerpt that follows.
#let wo(pfad, anker) = block(sticky: true, below: 0.6em)[Ort: #ort(pfad, anker)]

// An answer in the appendix, the target of the link in frage().
#let antwort(n, body) = [
  #metadata(none) #label("t-antwort-" + str(n))
  *Station #n.* #body
]

// ---------------------------------------------------------------------------------------------

= Wie diese Tour funktioniert

Das Systemhandbuch beschreibt `remote` nach Themen: Protokoll, Verbindung, Client, Server, Nebenläufigkeit, Lebensdauer. Diese Tour geht denselben Code in der Reihenfolge durch, in der man ihn am besten liest. Sie folgt einem Aufruf `add(1, 2)` von der Deklaration bis zum Ergebnis und hält an 27 Stationen.

Jede Station besteht aus denselben Teilen:

- *Ort und Auszug.* Der Code ist aus den Quelldateien gelesen und trägt die echten Zeilennummern. Am besten liegt der Editor daneben offen. Hervorgehobene Zeilen sind die, um die es geht.
- *Worauf achten.* Die zwei bis vier Dinge, die man an dieser Stelle verstanden haben sollte.
- *Frage.* Eine Frage, die man nach der Station beantworten können sollte. Die Antworten stehen im Anhang.
- *Im Handbuch.* Wo das Thema ausführlich steht, mit Begründung und Diagrammen.

Manche Stationen haben einen Vorschlag zum *Ausprobieren*: einen Test zum Starten, eine Zeile zum Ändern oder einen Haltepunkt für den Debugger. Die Tests liegen nach dem Bauen unter `build/Debug/tests/remote_tests`. Catch2 nimmt den Namen eines Tests als Argument, etwa `remote_tests "late responses to cancelled calls are discarded"`.

== Der Weg durch den Code

@abb-route zeigt die Route. Die Tour beginnt beim Nutzer, geht auf der Client-Seite nach unten bis zum Socket, auf der Server-Seite nach oben bis zum Handler und zur Antwort, und kommt über die Leseschleife des Clients zurück zum Aufrufer. Die letzte Etappe besucht die Ränder: Wiederverbinden, Schließen, Stoppen, Fehlercodes und Tests.

#figure(
  {
    let st(pos, titel, nummern, c, name) = node(
      pos,
      align(center)[#titel \ #text(size: 7.5pt, fill: c.darken(20%))[Station #nummern]],
      name: name, fill: hell(c), stroke: 0.7pt + c, width: 33mm,
    )
    diagram(
      spacing: (8mm, 5.5mm),
      node-inset: 5pt,
      node-corner-radius: 3pt,
      edge-stroke: 0.8pt,
      st((0, 0), [Nutzer: `kv_api.h`, `kv_server`], "1, 4", farbe.nutzer, <n>),
      st((0, 1), [`procedure`, `invocation`], "2, 3", farbe.api, <p>),
      st((0, 2), [`client::async_call`], "5", farbe.client, <a>),
      st((0, 3), [`transact`, `pending_call`], "8–10", farbe.client, <t>),
      st((0, 4), [Nachrichten packen], "6, 7", farbe.protokoll, <pk>),
      st((0, 5), [`connection::send`], "11", farbe.transport, <cs>),
      st((3.4, 5), [`connection::receive`], "12, 13", farbe.transport, <sr>),
      st((3.4, 4), [`parse_message`], "14", farbe.protokoll, <pm>),
      st((3.4, 3), [`accept`, `serve`], "15, 16", farbe.server, <sv>),
      st((3.4, 2), [`handle_request`], "19", farbe.server, <hr>),
      st((5.1, 2), [`add_procedure`, `invoke`], "17, 18", farbe.server, <ap>),
      st((3.4, 1), [`pack_result`, `pack_error`], "20", farbe.protokoll, <pr>),
      st((3.4, 0), [`connection::send`], "11", farbe.transport, <ss>),
      st((1.7, 3), [`receive_responses`], "21", farbe.client, <rr>),
      st((1.7, 0.7), [`call<Result>`, `make_exception`], "22", farbe.client, <cr>),
      edge(<n>, <p>, "-|>"),
      edge(<p>, <a>, "-|>"),
      edge(<a>, <t>, "-|>"),
      edge(<t>, <pk>, "-|>"),
      edge(<pk>, <cs>, "-|>"),
      edge(<cs>, <sr>, "-|>", stroke: 1.2pt + farbe.transport, klein[TCP: Anfrage]),
      edge(<sr>, <pm>, "-|>"),
      edge(<pm>, <sv>, "-|>"),
      edge(<sv>, <hr>, "-|>"),
      edge(<hr>, <ap>, "<|-|>"),
      edge(<hr>, <pr>, "-|>"),
      edge(<pr>, <ss>, "-|>"),
      edge(<ss>, (2.55, 0), (2.55, 3), <rr>, "-|>", stroke: 1.2pt + farbe.transport, klein[TCP: Antwort], label-side: left, label-pos: 0.5),
      edge(<rr>, <t>, "--|>", klein[`complete()`], label-side: left),
      edge(<t>, <cr>, "-|>"),
      edge(<cr>, <n>, "-|>", klein[Ergebnis], label-side: right),
    )
  },
  placement: auto,
  caption: [Die Route. Links die Client-Seite, rechts die Server-Seite. Die Stationen 23 bis 27 (Wiederverbinden, Schließen, Stoppen, Fehlercodes, Tests) liegen am Rand und fehlen im Bild.],
) <abb-route>

Die Stationen 6 und 7 (Protokoll) kommen in der Tour vor `transact`, obwohl sie im Ablauf danach liegen. So kennt man das Format der Nachrichten, bevor man sieht, wie sie verschickt werden.

#merke[Nach der Tour sollte man den Weg aus @abb-route frei aufzeichnen und an jedem Kasten sagen können, auf welchem Strand er läuft, wem die Daten gehören und was bei einem Fehler passiert.]

// ---------------------------------------------------------------------------------------------

= Etappe I: Die Oberfläche

Die erste Etappe zeigt, was ein Nutzer von `remote` sieht: eine Deklaration, eine Registrierung, einen Aufruf. Alles Weitere in der Tour ist die Antwort auf die Frage, wie diese drei Zeilen funktionieren.

== Station 1: Der Vertrag

#wo("examples/kv_store/kv_api.h", "namespace kv {")

#auszug("examples/kv_store/kv_api.h", "namespace kv {", markiert: ("kv.get",))

Das Beispiel `kv_store` ist ein Schlüssel-Wert-Speicher. Diese Datei ist seine ganze Schnittstelle. Server und Client binden sie beide ein, und mehr verbindet die beiden Programme nicht.

#achten(
  [Eine Prozedur ist ein *Name plus Signatur*. Der Name geht über die Leitung, die Signatur prüft der Compiler auf beiden Seiten.],
  [Es gibt keine IDL und keinen Codegenerator. Die Header-Datei ist die IDL.],
  [`inline constexpr` macht aus jeder Prozedur ein Objekt, das in allen Übersetzungseinheiten dasselbe ist (C++17), ohne Verstoß gegen die One-Definition-Rule.],
  [Die Typen sind gewöhnliche Standardtypen. msgpack-cxx kann sie serialisieren: `std::optional` als nil oder Wert, `std::vector` als Array.],
)

#frage(1)[Was passiert, wenn der Server `kv.get` mit `int` statt `std::string` als Argument registriert, der Client aber die Deklaration oben benutzt?]

#handbuch[Kapitel 1 „Überblick“, Abschnitt „Ein vollständiges Beispiel“; Kapitel 11 „C++-Techniken“, Abschnitt „`inline constexpr` und `consteval`“.]

== Station 2: `procedure`: Name und Signatur im Typ

#wo("include/remote/procedure.h", "class procedure<Result(Args...)> {")

#auszug("include/remote/procedure.h", "template<typename Signature>", zeilen: 2)
#auszug("include/remote/procedure.h", "class procedure<Result(Args...)> {", davor: 1, markiert: ("consteval", "(packer.pack(args), ...)", "pack_array(sizeof"))

#achten(
  [Das Primärtemplate `procedure<Signature>` ist nur deklariert. Die partielle Spezialisierung `procedure<Result(Args...)>` zerlegt einen Funktionstyp in Ergebnis und Argumente, so wie `std::function`.],
  [`operator()` *serialisiert sofort*: `pack_array` mit `sizeof...(Args)` Elementen, dann ein Faltausdruck über alle Argumente. Danach braucht niemand mehr die Argumente, auch nicht, wenn sie Referenzen auf Temporäre waren.],
  [Der Konstruktor ist `consteval`. Der Name ist ein `std::string_view` ohne eigene Kopie. `consteval` erzwingt, dass er zur Übersetzungszeit feststeht, also auf ein Literal mit statischer Lebensdauer zeigt und nicht baumeln kann.],
  [Die Parameter sind `const Args &...`: Wer `add(1, 2)` schreibt, bekommt die Umwandlungen und Prüfungen der Signatur, bevor etwas serialisiert wird.],
)

#probieren[Schreibe in einen Test `std::string n = "add"; remote::procedure<int(int, int)> p{n};`. Der Compiler lehnt das ab, weil `n` kein konstanter Ausdruck ist.]

#frage(2)[Warum serialisiert `operator()` die Argumente sofort, statt sie zu speichern und erst beim Senden zu packen?]

#handbuch[Kapitel 4 „Das Protokoll“, Abschnitt „Nachrichten packen“; Kapitel 11, Abschnitte „Partielle Spezialisierung auf einen Funktionstyp“ und „Faltausdrücke und `sizeof...`“; Entscheidungen in Kapitel 13.]

== Station 3: `invocation`: ein fertig gepackter Aufruf

#wo("include/remote/procedure.h", "class invocation {")

#auszug("include/remote/procedure.h", "class invocation {", davor: 2, markiert: ("invocation with_timeout",))

#achten(
  [Eine `invocation` enthält alles, was der Client zum Senden braucht: Name, gepackte Parameter und optional eine Zeitgrenze. Der Typparameter `Result` existiert nur im Typ. Er sagt `async_call`, in welchen Typ die Antwort umgewandelt wird.],
  [`with_timeout` ist mit `&&` qualifiziert. Es geht nur auf einem Rvalue, also direkt am Ausdruck `kv::get("x").with_timeout(100ms)`. Es verschiebt `*this` in das Ergebnis, statt den Puffer zu kopieren.],
  [`params_` ist ein `msgpack::sbuffer` und gehört der `invocation`. Der Name ist eine View auf das Literal aus Station 2.],
)

#frage(3)[Warum wäre ein `with_timeout` ohne `&&`-Qualifizierer, das `*this` verändert und eine Referenz zurückgibt, für dieses Muster schlechter?]

#handbuch[Kapitel 6 „Der Client“, Abschnitt „Fristen“; Kapitel 11, Abschnitt „Member mit Referenz-Qualifizierer“.]

== Station 4: Der Server des Beispiels

#wo("examples/kv_store/kv_server.cpp", "kv_store store{")

#auszug("examples/kv_store/kv_server.cpp", "kv_store store{", bis: "server.start();", markiert: ("-> boost::asio::awaitable<std::optional", "server.start();"))

#achten(
  [Handler sind gewöhnliche Lambdas. `put` gibt einen Wert zurück, `get` ein `awaitable`. Der Server erkennt beides am Rückgabetyp, siehe Station 18.],
  [Alle Prozeduren werden *vor* `start()` registriert. Danach ändert sich die Tabelle der Handler nie wieder, und genau deshalb kann sie ohne Sperre von vielen Threads gelesen werden.],
  [Der `io_context` wird weiter unten in `main` von mehreren Threads betrieben. Der Speicher selbst schützt seine `std::map` mit einem eigenen Strand.],
)

Der zweite Teil dazu ist der Speicher selbst:

#auszug("examples/kv_store/kv_store.h", "boost::asio::awaitable<void> put(", markiert: ("co_spawn(strand_",))

Jede Methode springt mit `co_spawn(strand_, …, use_awaitable)` auf den Strand des Speichers und von dort zurück. Verschiedene Verbindungen laufen auf verschiedenen Strands. Ohne diesen Strand würden ihre Handler gleichzeitig auf die Map zugreifen.

#frage(4)[Die Handler zweier Verbindungen können gleichzeitig laufen. Warum braucht `kv_store` trotzdem keinen Mutex?]

#handbuch[Kapitel 7 „Der Server“; Kapitel 8 „Nebenläufigkeit“, Abschnitt „Gemeinsamer Zustand in Handlern“.]

== Station 5: `client::async_call`: der Einstieg

#wo("include/remote/client.h", "auto client::async_call(")

#auszug("include/remote/client.h", "auto client::async_call(", davor: 1, markiert: ("next_msgid()", "pack_request(msgid", "impl_->strand(),"))
#auszug("include/remote/client.h", "Result client::call(", davor: 1)

#achten(
  [Drei Dinge passieren noch *auf dem Thread des Aufrufers*: die msgid wird gezogen (atomar), die Anfrage fertig gepackt, die Coroutine `call<Result>` erzeugt. Erst `co_spawn` bringt die Arbeit auf den Strand des Clients.],
  [`impl_` wird als `shared_ptr` *per Wert* an die Coroutine übergeben. Der Aufruf hält `client_impl` am Leben, auch wenn der Nutzer seinen `client` vorher zerstört.],
  [Der Rückgabetyp ist `auto`: Was `async_call` liefert, hängt vom Completion Token ab. Mit `use_awaitable` ist es ein `awaitable<Result>`, mit `use_future` ein `std::future<Result>`, mit einem Lambda nichts.],
  [`call()` ist nur `async_call` mit `use_future` und `get()`. Es blockiert den aufrufenden Thread.],
)

#vorsicht[`call()` auf dem einzigen Thread, der den `io_context` betreibt, wartet für immer: Der Thread blockiert in `get()`, und niemand führt die Coroutine aus, die das Future erfüllen würde.]

#frage(5)[Warum zieht `async_call` die msgid auf dem Thread des Aufrufers und nicht erst auf dem Strand, und warum genügt dafür `memory_order_relaxed`?]

#handbuch[Kapitel 2 „Grundlagen“, Abschnitt „Completion Tokens“; Kapitel 3 „Architektur“, Abschnitt „Griff und Implementierung“; Kapitel 6, Abschnitte „Ein Aufruf beginnt“ und „Nachrichten-IDs“.]

// ---------------------------------------------------------------------------------------------

= Etappe II: Hinaus auf die Leitung

Bevor die Tour dem Aufruf in `transact` folgt, schaut sie sich an, wie Nachrichten aussehen. Dann folgt sie der Anfrage vom Eintragen in die Tabelle bis zum Socket.

== Station 6: Die drei Nachrichten

#wo("include/remote/detail/protocol.h", "struct request {")

#auszug("include/remote/detail/protocol.h", "// Messages follow the msgpack-rpc specification", bis: "// [code, message] as error")
#auszug("include/remote/detail/protocol.h", "// The msgpack::object and std::string_view members", bis: "using message = std::variant", markiert: ("std::string_view method;",))

#achten(
  [msgpack-rpc kennt genau drei Nachrichten, alle als msgpack-Array mit einem Typ vorne. `remote` bildet sie auf drei Structs und einen `std::variant` ab.],
  [Die Felder sind *Sichten*: `msgpack::object` und `std::string_view` zeigen in die Zone des `object_handle`, aus dem die Nachricht stammt. Sie gelten nur, solange dieses Handle lebt. Diese Regel kommt in Station 16 und 19 wieder.],
  [Die Structs sind trivial kopierbar. Eine Kopie kopiert nur Zeiger und Längen, nie Daten.],
)

#frage(6)[Was ginge schief, wenn der Server das `object_handle` einer Anfrage zerstört, bevor ihr Handler fertig ist?]

#handbuch[Kapitel 2, Abschnitte „msgpack“ und „msgpack-rpc“; Kapitel 4, Abschnitt „Ein Aufruf Byte für Byte“; Kapitel 9 „Lebensdauer und Speicher“, Abschnitt „Der Speicher von msgpack“.]

== Station 7: `pack_request`: Bytes aneinanderhängen

#wo("src/protocol.cpp", "msgpack::sbuffer pack_request(")

#auszug("src/protocol.cpp", "msgpack::sbuffer pack_request(", markiert: ("buffer.write(params",))

#achten(
  [Die Parameter sind schon ein fertiges msgpack-Array (Station 2). msgpack-Werte begrenzen sich selbst, also kann man ihre Bytes einfach hinter den Kopf schreiben. Es wird nichts erneut serialisiert.],
  [`pack_array(4)` kündigt vier Elemente an. Die ersten drei packt der Packer, das vierte kommt mit `buffer.write`.],
  [Die msgid ist ein `uint32_t`. msgpack wählt die kürzeste Kodierung, für kleine IDs also ein einziges Byte.],
)

#frage(7)[Für `add(1, 2)` mit msgid 0: Wie viele Bytes hat die Anfrage, und wie sehen sie aus?]

#handbuch[Kapitel 4, Abschnitte „Ein Aufruf Byte für Byte“ und „Nachrichten packen“.]

== Station 8: `pending_call`: der Treffpunkt

#wo("src/client.cpp", "struct client_impl::pending_call {")

#auszug("src/client.cpp", "struct client_impl::pending_call {", davor: 2, markiert: ("void complete()", "boost::asio::steady_timer signal;", "bool done"))

#achten(
  [Ein `pending_call` ist der Ort, an dem sich der wartende Aufruf und die Leseschleife treffen. Die Leseschleife legt dort Ergebnis oder Fehler ab und weckt den Aufruf.],
  [Das Wecken übernimmt ein `steady_timer`. Er läuft zur Frist ab, und `cancel()` weckt den Wartenden vorzeitig. `done` sagt danach, *warum* er aufgewacht ist.],
  [`response` hält das ganze `object_handle` der Antwort, `result` zeigt in dessen Zone. Beides bleibt zusammen.],
  [`conn` ist ein roher Zeiger, der nur verglichen und nie dereferenziert wird. Er sagt, auf welcher Verbindung der Aufruf wartet (Station 23).],
)

#frage(8)[Welche Alternativen zum Timer als Signal gibt es, und warum ist der Timer hier die einfachste?]

#handbuch[Kapitel 6, Abschnitt „Der Timer als Signal“ mit der Fallunterscheidung.]

== Station 9: `transact`: eintragen, senden, warten

#wo("src/client.cpp", "boost::asio::awaitable<msgpack::object_handle> client_impl::transact(")

#auszug("src/client.cpp", "boost::asio::awaitable<msgpack::object_handle> client_impl::transact(", markiert: ("pending_calls_.emplace", "scope_exit unregister", "call.signal.async_wait", "operation_aborted"))

Das ist die wichtigste Funktion des Clients. Man sollte sie Zeile für Zeile erklären können:

#achten(
  [Der `pending_call` ist eine *lokale Variable*. Er liegt im Frame der Coroutine, und die Tabelle bekommt nur seine Adresse. Es gibt keine Allokation pro Aufruf außer dem Frame selbst.],
  [`scope_exit` trägt den Aufruf auf *jedem* Weg aus: Ergebnis, Ausnahme, Abbruch, oder ein Frame, der zerstört wird, ohne je fortzusetzen. Darum zeigt die Tabelle nie auf einen toten `pending_call`.],
  [Nach dem Aufwachen entscheidet `done`, nicht `ec`: `done` gesetzt heißt Antwort oder Verbindungsende. Sonst war es die Frist (`ec` leer) oder ein Abbruch durch den Aufrufer (`ec` gesetzt).],
  [Alles läuft auf dem Strand des Clients. Zwischen `emplace` und `co_await` kann niemand dazwischenkommen, weil die Coroutine dort nicht unterbrochen wird.],
)

#probieren[Setze einen Haltepunkt auf die Zeile mit `async_wait` und einen auf `call.complete()` in `receive_responses` (Station 21). Starte den Test „calls return the result of the handler“ und beobachte, dass beide auf demselben Thread nacheinander erreicht werden.]

#frage(9)[Läuft die Frist ab und kommt im selben Moment die Antwort: Welches Ergebnis bekommt der Aufrufer, und warum ist das korrekt?]

#handbuch[Kapitel 6, Abschnitte „`transact`: senden und warten“ und „Der Timer als Signal“; Kapitel 9, Abschnitt „Der Zeiger auf `pending_call`“.]

== Station 10: `deadline_after`: Zeit ohne Überlauf

#wo("src/client.cpp", "std::chrono::steady_clock::time_point deadline_after(")

#auszug("src/client.cpp", "std::chrono::steady_clock::time_point deadline_after(", davor: 2, markiert: ("duration_cast<std::chrono::milliseconds>",))

#achten(
  [Null oder negativ heißt „keine Frist“: Der Timer läuft dann bis `time_point::max()`, also praktisch nie ab.],
  [`now + timeout` kann überlaufen. `steady_clock` zählt in Nanosekunden, und `milliseconds::max()` passt dort nicht hinein. Deshalb wird in Millisekunden verglichen und große Werte werden als „keine Frist“ behandelt.],
  [Die Frist der `invocation` hat Vorrang vor `options::call_timeout` (`value_or` in Station 9).],
)

#frage(10)[Warum vergleicht der Code `timeout` mit `max() - now` in Millisekunden, statt `now + timeout` zu rechnen und auf Überlauf zu prüfen?]

#handbuch[Kapitel 6, Abschnitt „Fristen“; Kapitel 11, Abschnitt „Überlauf bei `std::chrono`“.]

== Station 11: `send` und `write_next`: die Schreib-Queue

#wo("src/connection.cpp", "void connection::send(")

#auszug("src/connection.cpp", "void connection::send(", markiert: ("write_queue_.size() == 1",))
#auszug("src/connection.cpp", "void connection::write_next()", markiert: ("self = shared_from_this()", "pop_front"))

#achten(
  [Auf einem Socket darf nur ein `async_write` gleichzeitig laufen. Sonst können sich die Bytes zweier Nachrichten vermischen. Die Queue reiht alle weiteren ein.],
  [Die laufende Nachricht *bleibt vorne in der Queue*, bis sie geschrieben ist. Das hält ihren Puffer am Leben und zeigt `send()`, dass schon geschrieben wird (`size() == 1` heißt: niemand schreibt).],
  [Der Completion Handler hält per `shared_from_this()` die Verbindung am Leben, solange geschrieben wird.],
  [Ein Schreibfehler leert die Queue und schließt die Verbindung. Den Fehler meldet dann die Leseschleife, siehe Station 21.],
)

#frage(11)[Die Server-Seite benutzt dieselbe Funktion. Warum dürfen dort viele Handler-Coroutinen `send()` aufrufen, ohne sich abzustimmen?]

#handbuch[Kapitel 5 „Die Verbindung“, Abschnitt „Nachrichten senden“.]

// ---------------------------------------------------------------------------------------------

= Etappe III: Auf dem Server

Die Anfrage ist unterwegs. Die dritte Etappe zeigt, wie der Server sie liest, prüft, dem richtigen Handler gibt und die Antwort baut.

== Station 12: Die Verbindung entsteht

#wo("src/connection.cpp", "connection::connection(")

#auszug("src/connection.cpp", "connection::connection(", markiert: ("reference_large_payloads, nullptr", "no_delay"))

Der Konstruktor gibt dem Unpacker zwei Dinge mit: eine Funktion, die für große Werte entscheidet, ob sie kopiert werden, und die Grenzen.

#auszug("src/connection.cpp", "bool reference_large_payloads(", davor: 10)
#auszug("src/connection.cpp", "msgpack::unpack_limit limits_for(", davor: 7, markiert: ("std::max(opts.max_elements, min_elements)",))

#achten(
  [*Referenzen in den Lesepuffer:* Strings, Binärdaten und Erweiterungen ab 64 KiB werden nicht in die Zone kopiert, sondern bleiben im Lesepuffer, und die Zone hält den Puffer fest. Kleine Werte werden kopiert, damit eine Anfrage von ein paar Bytes keinen 64-KiB-Puffer festhält.],
  [*Grenzen gegen Speicherangriffe:* msgpack reserviert Speicher für alle Elemente eines Arrays, sobald es den Kopf liest. Ohne Grenze könnten fünf Bytes Gigabytes anfordern. `max_elements` begrenzt das, und das Minimum 4 sorgt dafür, dass gültige Nachrichten nie abgelehnt werden.],
  [`TCP_NODELAY` schaltet den Nagle-Algorithmus ab. Kleine Anfragen sollen sofort hinausgehen, statt auf weitere Daten zu warten.],
)

#vorsicht[msgpack prüft die Grenzen für str, bin und ext nur bei kopierten Werten. Referenzierte Werte bremst erst die Byte-Zählung in `receive()` (Station 13). Beide Mechanismen zusammen ergeben die Grenze.]

#frage(12)[Warum ist `max_elements` nach unten auf 4 begrenzt?]

#handbuch[Kapitel 5, Abschnitte „Der Konstruktor“, „Grenzen“ und „Referenzen in den Lesepuffer“; Funde in Kapitel 13.]

== Station 13: `receive`: Nachrichten aus dem Bytestrom

#wo("src/connection.cpp", "connection::receive()")

#auszug("src/connection.cpp", "boost::asio::awaitable<msgpack::object_handle> connection::receive()", markiert: ("unpacker_.next(message)", "message_size_ +=", "const std::size_t pending", "reserve_buffer"))

TCP liefert Bytes, keine Nachrichten. `receive()` macht daraus Nachrichten:

#achten(
  [*Zuerst parsen, dann lesen.* Ein Lesevorgang kann mehrere Nachrichten enthalten, wenn der Client Anfragen hintereinander schickt. Darum versucht `next()` es zuerst mit dem, was schon im Puffer liegt.],
  [*Bytes zählen.* `message_size_` sammelt die verbrauchten Bytes der aktuellen Nachricht über mehrere Lesevorgänge. `pending` addiert die Bytes, die der Unpacker noch zurückhält, etwa den Inhalt eines langen Strings.],
  [*Fehler übersetzen.* `size_overflow` (eine Grenze aus Station 12) wird zu `message_too_large`, jeder andere Parserfehler zu `protocol_error`. Die Reihenfolge der `catch`-Blöcke ist wichtig, weil `size_overflow` von `unpack_error` erbt.],
  [*Lesen in den Puffer des Unpackers.* `reserve_buffer` und `buffer_consumed` lassen den Socket direkt in den Puffer des Unpackers schreiben, ohne Zwischenkopie.],
)

#probieren[Vertausche die beiden `catch`-Blöcke. Clang warnt sofort, dass der zweite Handler nie erreicht wird, und mit `REMOTE_WARNINGS_AS_ERRORS` bricht der Build ab. Ohne diese Option schlagen „clients reject oversized responses“ und „clients reject responses with more elements than max_elements“ fehl, weil der Fehler jetzt `protocol_error` heißt statt `message_too_large`.]

#frage(13)[Ein Angreifer schickt den Kopf eines Strings, der 4 GiB ankündigt, und dann tröpfchenweise Daten. Wann und wodurch wird die Verbindung geschlossen?]

#handbuch[Kapitel 5, Abschnitt „Nachrichten lesen: `receive()`“ mit Ablaufdiagramm und Beispiel.]

== Station 14: `parse_message`: Prüfen und Zerlegen

#wo("src/protocol.cpp", "message parse_message(")

#auszug("src/protocol.cpp", "message parse_message(", markiert: (".method = parse_method(fields[2])",))
#auszug("src/protocol.cpp", "std::string_view parse_method(", davor: 1)

#achten(
  [Jede Nachricht wird vollständig geprüft, bevor jemand sie benutzt: Array, Typ, Anzahl der Elemente, Typ jedes Feldes. Ein Fehler ist immer `protocol_error` und beendet die Verbindung.],
  [Benannte Initialisierer (`.msgid = …`) machen die Zuordnung der Felder lesbar und sind seit C++20 erlaubt.],
  [Der Methodenname wird *nicht kopiert*. Er ist eine View in die Nachricht. Das erspart pro Anfrage einen `std::string`.],
)

#frage(14)[Was passiert mit einer Antwort-Nachricht (Typ 1), die beim Server ankommt?]

#handbuch[Kapitel 4, Abschnitt „Nachrichten zerlegen“ mit der Tabelle der Prüfungen.]

== Station 15: `accept`: ein Strand je Verbindung

#wo("src/server.cpp", "static boost::asio::awaitable<void> accept(")

#auszug("src/server.cpp", "static boost::asio::awaitable<void> accept(", markiert: ("make_strand(self->executor_)", "if (self->stopped_)", "co_spawn(conn->executor(), serve"))

#achten(
  [Jeder Socket bekommt *seinen eigenen Strand*. Alles, was zu einer Verbindung gehört (Lesen, Schreiben, Handler), läuft darauf. Verschiedene Verbindungen laufen parallel.],
  [Schlägt `accept` fehl, meist weil die Dateideskriptoren ausgehen, wartet die Schleife 100 ms, statt im Kreis zu laufen.],
  [Der Mutex schützt nur `connections_` und `stopped_`. Die Prüfung von `stopped_` unter dem Mutex schließt das Rennen mit `stop()`: Eine Verbindung, die nach dem Stopp angenommen wird, wird sofort geschlossen.],
  [`connections_` speichert `weak_ptr`: Der Server besitzt seine Verbindungen nicht, er will sie nur finden können.],
)

#frage(15)[Warum braucht der Server einen Mutex, der Client aber nicht?]

#handbuch[Kapitel 7, Abschnitt „Verbindungen annehmen“; Kapitel 8, Abschnitte „Das Modell in einem Satz“ und „Wer berührt was“.]

== Station 16: `serve`: die Leseschleife des Servers

#wo("src/server.cpp", "static boost::asio::awaitable<void> serve(")

#auszug("src/server.cpp", "static boost::asio::awaitable<void> serve(", markiert: ("handle_request(self, conn, *req, std::move(handle))",))

#achten(
  [Jede Anfrage bekommt *ihre eigene Coroutine*. Ein Handler, der wartet, hält die nächsten Anfragen nicht auf. Antworten können deshalb in anderer Reihenfolge zurückgehen, als die Anfragen kamen. Die msgid ordnet sie beim Client zu.],
  [`*req` wird kopiert, `handle` verschoben. Die Views im `request` zeigen in die Zone, und das Verschieben des Handles bewegt nur den Zeiger auf die Zone. Die Views bleiben gültig.],
  [Endet die Schleife (Gegenseite weg, Protokollfehler), schließt `serve` die Verbindung und trägt sie aus. Laufende Handler halten die Verbindung über ihren `shared_ptr` noch am Leben, ihre Antworten verwirft `send()`.],
)

#frage(16)[Welche Garantie über die Reihenfolge gibt der Server einem Client, der zwei Anfragen auf derselben Verbindung schickt?]

#handbuch[Kapitel 7, Abschnitt „Die Leseschleife“ mit Zeitdiagramm; Entscheidung „Eine Coroutine je Anfrage“.]

== Station 17: `add_procedure`: die Typlöschung

#wo("include/remote/server.h", "void server::add_procedure(")

#auszug("include/remote/server.h", "using procedure_handler =", davor: 2, zeilen: 2)
#auszug("include/remote/server.h", "void server::add_procedure(", davor: 1, markiert: ("static_assert", "std::make_shared<Handler>", "add_handler(proc.name()"))

Hier wird aus vielen Handler-Typen ein einziger: `procedure_handler` nimmt ein msgpack-Objekt mit den Parametern und liefert ein `awaitable`, das das gepackte Ergebnis ergibt.

#achten(
  [Die `static_assert`s prüfen zur Übersetzungszeit, ob der Handler zur Signatur passt. Ein falscher Handler ergibt eine lesbare Fehlermeldung statt hunderter Zeilen Template-Fehler.],
  [`std::decay_t<Args>`: Aus `const std::string &` wird `std::string`. Die umgewandelten Argumente gehören dem Tupel, nicht der Nachricht.],
  [Der Handler wird in einen `shared_ptr` gelegt. `std::function` verlangt ein kopierbares Funktionsobjekt. Das Lambda mit dem `shared_ptr` ist kopierbar, auch wenn der Handler selbst nur verschiebbar ist.],
  [`awaitable_value<handler_result>::type` braucht in C++20 kein `typename` mehr, weil hier nur ein Typ stehen kann.],
)

#frage(17)[Wo genau geht die Typinformation verloren, und was weiß `server_impl` danach noch über einen Handler?]

#handbuch[Kapitel 7, Abschnitt „Prozeduren registrieren: die Typlöschung“ mit Diagramm; Kapitel 11, Abschnitte „Typmerkmale und `static_assert`“ und „Typlöschung“.]

== Station 18: `convert_arguments` und `invoke`

#wo("include/remote/server.h", "Tuple convert_arguments(")

#auszug("include/remote/server.h", "Tuple convert_arguments(", davor: 1)
#auszug("include/remote/server.h", "struct is_awaitable : std::false_type", davor: 1, zeilen: 5)
#auszug("include/remote/server.h", "boost::asio::awaitable<msgpack::sbuffer> invoke(", davor: 1, markiert: ("if constexpr",))

#achten(
  [`convert_arguments` prüft zuerst die Anzahl, dann wandelt msgpack das Array in das Tupel um. Beide Fehler werden zu `invalid_arguments`, das der Server als Fehlercode 5 meldet.],
  [Die Umwandlung passiert *eifrig* im Lambda aus Station 17, also bevor `invoke` überhaupt aufgerufen wird. Ein Argumentfehler kann deshalb nie mit einem Fehler des Handlers verwechselt werden.],
  [`invoke` unterscheidet mit `if constexpr` vier Fälle: Ergebnis `void` oder nicht, Handler synchron oder `awaitable`. Nur der passende Zweig wird übersetzt.],
  [`is_awaitable` ist das klassische Muster aus Primärtemplate (`false`) und partieller Spezialisierung (`true`).],
)

#frage(18)[Warum nimmt `invoke` den Handler als `shared_ptr` und das Tupel per Wert, statt beides per Referenz?]

#handbuch[Kapitel 7, Abschnitt „Prozeduren registrieren: die Typlöschung“, Unterabschnitt zu den vier Fällen; Kapitel 11, Abschnitt „`if constexpr`“.]

== Station 19: `handle_request`: ausführen und antworten

#wo("src/server.cpp", "static boost::asio::awaitable<void> handle_request(")

#auszug("src/server.cpp", "static boost::asio::awaitable<void> handle_request(", davor: 1, markiert: ("handlers_.find(req.method)", "co_await std::move(invocation)", "catch (const invalid_arguments"))

#achten(
  [Der Parameter `handle` wird nie benutzt. Er hält nur die Zone am Leben, auf die `req.method` und `req.params` zeigen. `[[maybe_unused]]` sagt das dem Compiler.],
  [`handlers_.find(req.method)` sucht mit einem `string_view` in einer Map mit `std::string`-Schlüsseln. Das geht dank *heterogener Suche*: Hash und Vergleich sind „transparent“ (siehe unten).],
  [Jeder Weg endet mit genau einer Antwort: Ergebnis, `unknown_procedure`, `invalid_arguments` oder `procedure_failed` mit dem Text der Ausnahme.],
)

#auszug("src/server.cpp", "struct transparent_string_hash {", davor: 2)

#frage(19)[Was ist der Unterschied zwischen dem Aufruf `it->second(req.params)` und dem `co_await` in der Zeile darunter? Wann läuft der Handler wirklich?]

#handbuch[Kapitel 7, Abschnitt „Eine Anfrage ausführen“ mit der Tabelle der Antworten; Kapitel 11, Abschnitt „Heterogene Suche“.]

// ---------------------------------------------------------------------------------------------

= Etappe IV: Der Rückweg

Die Antwort ist gepackt. Die vierte Etappe führt sie zurück zum Aufrufer.

== Station 20: Antworten und Fehlerobjekte packen

#wo("src/protocol.cpp", "msgpack::sbuffer pack_error(")

#auszug("src/protocol.cpp", "msgpack::sbuffer pack_result(")
#auszug("src/protocol.cpp", "msgpack::sbuffer pack_error(", markiert: ("pack_array(2)",))

#achten(
  [Erfolg: `[1, msgid, nil, result]`. Das Ergebnis ist wie die Parameter schon serialisiert und wird nur angehängt.],
  [Fehler: `[1, msgid, [code, message], nil]`. Das Fehlerobjekt ist eine Festlegung von `remote`. Die Spezifikation von msgpack-rpc lässt seinen Inhalt offen.],
  [Die Codes 4, 5 und 6 gehören damit zum Format auf der Leitung und dürfen sich nie ändern.],
)

#frage(20)[Welche Codes aus `remote::error` können über die Leitung gehen, und welche entstehen nur lokal?]

#handbuch[Kapitel 4, Abschnitt „Fehler auf der Leitung“; Kapitel 10 „Fehler“, Abschnitt „Die Fehlercodes“.]

== Station 21: `receive_responses`: die Leseschleife des Clients

#wo("src/client.cpp", "boost::asio::awaitable<void> client_impl::receive_responses(")

#auszug("src/client.cpp", "boost::asio::awaitable<void> client_impl::receive_responses(", markiert: ("pending_calls_.find(resp->msgid)", "call.complete();", "fail_pending_calls(conn.get(), reason)"))

#achten(
  [Die Schleife sucht die msgid in der Tabelle. Fehlt sie, wurde der Aufruf abgebrochen oder ist abgelaufen, und die späte Antwort wird verworfen.],
  [Bei Erfolg wandert das ganze Handle in den `pending_call`. `result` zeigt in seine Zone.],
  [`complete()` setzt nur `done` und bricht den Timer ab. Der Wartende läuft *nicht sofort* weiter, sondern erst, wenn diese Schleife beim nächsten `co_await` den Strand freigibt.],
  [Wenn die Schleife endet, schließt sie die Verbindung, setzt `connection_` nur dann zurück, wenn es noch dieselbe ist, und lässt alle Aufrufe auf dieser Verbindung scheitern.],
)

#frage(21)[Warum prüft der Code `self->connection_ == conn`, bevor er `connection_` zurücksetzt?]

#handbuch[Kapitel 6, Abschnitt „Antworten empfangen“; Kapitel 8, Abschnitt „Schleife über die Tabelle, während Coroutinen sich austragen“.]

== Station 22: `call<Result>` und `make_exception`: das Ergebnis

#wo("include/remote/client.h", "boost::asio::awaitable<Result> client_impl::call(")

#auszug("include/remote/client.h", "boost::asio::awaitable<Result> client_impl::call(", davor: 1, markiert: ("as<Result>()", "invalid_result"))

Nach dem Aufwachen gibt `transact` ein neues Handle zurück: das Ergebnisobjekt mit der Zone der Antwort (letzte Zeile in Station 9). `call<Result>` wandelt es in den deklarierten Typ um. Schlägt die Umwandlung fehl, passt der Server nicht zur Deklaration, und der Aufruf scheitert mit `invalid_result`.

Hat der Server einen Fehler geschickt, hat die Leseschleife schon eine Ausnahme daraus gemacht:

#auszug("src/protocol.cpp", "std::exception_ptr make_exception(", markiert: ("case static_cast<int>(error::unknown_procedure):",))

#achten(
  [Nur die Codes 4 bis 6 werden übernommen. Alles andere wird `procedure_failed`, mit dem Text, den die Gegenseite geschickt hat. So kann ein fremder Server keine lokalen Codes wie `timed_out` vortäuschen.],
  [Andere Implementierungen schicken oft nur einen String, auch der wird verstanden.],
  [Die Ausnahme ist immer `boost::system::system_error`. `co_spawn` fängt sie und reicht sie an das Token weiter: als Ausnahme bei `co_await`, aus `get()` beim Future, als `exception_ptr` bei einem Callback.],
)

#frage(22)[Wie prüft ein Aufrufer, ob ein Aufruf an einer unbekannten Prozedur gescheitert ist?]

#handbuch[Kapitel 6, Abschnitt „Antworten empfangen“; Kapitel 10, Abschnitt „Wie ein Fehler beim Aufrufer ankommt“ mit Diagramm.]

// ---------------------------------------------------------------------------------------------

= Etappe V: Die Ränder

Der Weg eines Aufrufs ist vollständig. Die letzte Etappe besucht die Stellen, an denen Dinge enden: Verbindungen, Clients, Server.

== Station 23: Wiederverbinden und Aufrufe scheitern lassen

#wo("src/client.cpp", "void client_impl::attach(")

#auszug("src/client.cpp", "void client_impl::attach(")
#auszug("src/client.cpp", "void client_impl::fail_pending_calls(", markiert: ("call->conn == conn",))

#achten(
  [`attach` schließt eine alte Verbindung und startet für die neue eine eigene Leseschleife. Die alte Schleife bemerkt das Schließen und lässt die Aufrufe auf der alten Verbindung scheitern.],
  [`fail_pending_calls` filtert nach `conn`. Aufrufe, die schon auf der neuen Verbindung warten, bleiben unberührt. Dafür steht der rohe Zeiger im `pending_call`.],
  [Die Schleife über `pending_calls_` ist sicher, obwohl jeder geweckte Aufruf sich selbst austrägt. Geweckte Coroutinen laufen erst weiter, wenn die Schleife fertig ist und den Strand freigibt.],
)

#frage(23)[Was wäre falsch, wenn `complete()` die wartende Coroutine sofort fortsetzen würde, statt nur den Timer abzubrechen?]

#handbuch[Kapitel 6, Abschnitt „Verbinden“; Kapitel 8, Abschnitt „Schleife über die Tabelle, während Coroutinen sich austragen“ mit dem Vergleich.]

== Station 24: Schließen, benachrichtigen, zerstören

#wo("src/client.cpp", "void client_impl::close()")

#auszug("src/client.cpp", "void client_impl::notify(", markiert: ("boost::asio::dispatch(strand_",))
#auszug("src/client.cpp", "void client_impl::close()", markiert: ("boost::asio::dispatch(strand_",))
#auszug("src/client.cpp", "client::~client()")

#achten(
  [`notify` und `close` sind gewöhnliche Funktionen, die man von jedem Thread aufrufen darf. Sie *schicken* ihre Arbeit mit `dispatch` auf den Strand, statt den Zustand direkt anzufassen.],
  [Das Lambda hält `client_impl` mit `shared_from_this()` am Leben, bis es gelaufen ist.],
  [Der Destruktor des `client` schließt nur. Laufende Aufrufe scheitern danach über die Leseschleife und halten `client_impl` bis dahin selbst am Leben.],
  [Destruktoren dürfen nicht werfen. Der leere `catch` ist begründet und für clang-tidy markiert.],
)

#frage(24)[Der Nutzer zerstört den `client`, während ein Aufruf wartet. Welche Objekte leben noch, wer hält sie, und wie endet der Aufruf?]

#handbuch[Kapitel 6, Abschnitt „Benachrichtigen, schließen, blockieren“; Kapitel 9, Abschnitt „Wenn der Nutzer seinen Griff zerstört“ mit Diagramm.]

== Station 25: Den Server stoppen

#wo("src/server.cpp", "void stop() {")

#auszug("src/server.cpp", "void stop() {", markiert: ("stopped_ = true;", "weak_conn.lock()"))

#achten(
  [Der Acceptor gehört seinem Strand, also wird er dort geschlossen. Die Schleife aus Station 15 endet mit `operation_aborted`.],
  [Jede Verbindung wird auf *ihrem* Strand geschlossen. `stop()` selbst darf von jedem Thread kommen.],
  [`weak_ptr::lock()` überspringt Verbindungen, die gerade enden. Der Mutex sorgt mit `stopped_` dafür, dass keine neue Verbindung durchrutscht.],
)

#frage(25)[Was bekommt ein Client, dessen Aufruf gerade auf dem Server läuft, wenn der Server gestoppt wird?]

#handbuch[Kapitel 7, Abschnitt „Stoppen“; Kapitel 10, Abschnitt „Fehler, die ganze Verbindungen betreffen“.]

== Station 26: Fehlercodes

#wo("include/remote/error.h", "enum class error {")

#auszug("include/remote/error.h", "enum class error {", davor: 4)
#auszug("include/remote/error.h", "inline boost::system::error_code make_error_code(", zeilen: 3)
#auszug("include/remote/error.h", "template<>", zeilen: 2)

#achten(
  [`error` ist ein gewöhnliches `enum class`. Die Spezialisierung von `is_error_code_enum` erlaubt die implizite Umwandlung in `boost::system::error_code`, `make_error_code` findet Boost per ADL im Namensraum `remote`.],
  [Dadurch funktioniert `ec == remote::error::timed_out` und `throw system_error{error::not_connected}`.],
  [Die Kategorie (in `src/error.cpp`) ist ein funktionslokales `static`: thread-sicher initialisiert, eine Instanz für das ganze Programm. Fehlercodes werden über die Adresse der Kategorie verglichen.],
)

#frage(26)[Warum ist es wichtig, dass `error_category()` immer dasselbe Objekt zurückgibt?]

#handbuch[Kapitel 10, Abschnitte „Die Fehlercodes“ und „Wo welcher Fehler entsteht“; Kapitel 11, Abschnitt „`error_category` und ADL“.]

== Station 27: Die Tests als Werkzeug

#wo("tests/test_client_server.cpp", "T run(asio::awaitable<T> task) {")

#auszug("tests/test_client_server.cpp", "T run(asio::awaitable<T> task) {", davor: 2, markiert: ("io.run_for(test_timeout)",))

Fast jeder Test läuft über diese Hilfsfunktion. Sie startet eine Coroutine auf dem `io_context` des Fixtures, betreibt ihn auf dem Thread des Tests, bis die Coroutine fertig ist, und gibt das Ergebnis zurück oder wirft die Ausnahme. Nach zehn Sekunden bricht sie ab, damit ein Fehler den Testlauf nicht aufhängt.

Ein Test, der zeigt, wie Abbruch und späte Antworten zusammenspielen:

#auszug("tests/test_client_server.cpp", "late responses to cancelled calls are discarded", markiert: ("|| timeout.async_wait",))

#achten(
  [`operator||` aus den Awaitable-Operatoren wartet auf das erste von zwei Ereignissen und bricht das andere ab. Der Abbruch erreicht über den Cancellation Slot das `async_wait` in `transact` (Station 9).],
  [Die Antwort auf den abgebrochenen Aufruf kommt später an, während der zweite Aufruf wartet. Die Leseschleife findet ihre msgid nicht mehr und verwirft sie (Station 21).],
  [Die Tests laufen auch unter AddressSanitizer, UndefinedBehaviorSanitizer und ThreadSanitizer. Ein vergessenes Austragen in `transact` wäre dort ein Zugriff auf freigegebenen Speicher.],
)

#probieren[Entferne die Zeile mit `scope_exit` in `transact` und starte diesen Test im Build `build/asan`. ASan meldet einen heap-use-after-free, nämlich den Zugriff auf den Frame der abgebrochenen Coroutine. Danach die Zeile wiederherstellen.]

#frage(27)[Warum betreiben die Tests den `io_context` auf dem Test-Thread selbst, statt ihn in einem Hintergrund-Thread laufen zu lassen?]

#handbuch[Kapitel 12 „Build, Tests und Werkzeuge“, Abschnitt „Die Teststrategie“.]

// ---------------------------------------------------------------------------------------------

= Zum Schluss: Prüfe dich selbst

Wer die Tour durch hat, sollte die folgenden Aufgaben ohne Blick in den Code lösen können. Jede entspricht einer Frage, die in einem Gespräch über `remote` kommen kann.

+ *Der Weg eines Aufrufs.* Erkläre `co_await client.async_call(add(1, 2))` von der Deklaration bis zum Ergebnis. Nenne an jeder Stelle den Strand und den Besitzer der Daten.
+ *Die Zuordnung.* Wie findet eine Antwort ihren Aufrufer, und was passiert mit einer Antwort, deren Aufrufer nicht mehr wartet?
+ *Die vier Arten aufzuwachen.* Antwort, Frist, Abbruch, Verbindungsende: Wie unterscheidet `transact` sie, und warum entscheidet `done` und nicht der Fehlercode?
+ *Nebenläufigkeit.* Warum gibt es genau einen Mutex im ganzen Code, und was schützt er? Was schützen stattdessen die Strands?
+ *Lebensdauer.* Warum nehmen alle Coroutinen `self` als `shared_ptr` per Wert? Was hält die Zone einer Anfrage am Leben, bis der Handler fertig ist?
+ *Typen.* Wie kommt ein Handler beliebigen Typs in eine `std::function`? Wo prüft der Compiler, dass Client und Server zusammenpassen, und wo kann es trotzdem zur Laufzeit scheitern?
+ *Robustheit.* Welche drei Grenzen schützen den Server vor einem bösartigen Client, und wo greift jede?
+ *Entscheidungen.* Nenne drei Entscheidungen aus Kapitel 13 des Handbuchs mit ihrer Begründung und der Alternative, die verworfen wurde.

// ---------------------------------------------------------------------------------------------

= Anhang: Antworten

#set par(justify: false)

#antwort(1)[Die Deklaration auf der Client-Seite verlangt `std::string`, also packt der Client einen String. Der Server versucht, ihn in `int` umzuwandeln, und das scheitert in `convert_arguments`. Der Aufruf endet mit `invalid_arguments`. Der Compiler bemerkt das nicht, weil Server und Client hier verschiedene Deklarationen benutzen. Die gemeinsame Header-Datei ist genau dazu da, das zu verhindern.]

#antwort(2)[Weil die Argumente dann nicht mehr leben müssen. `add(x, y)` kann Temporäre, Referenzen und Views enthalten, und der Aufruf läuft asynchron weiter, wenn der Ausdruck längst vorbei ist. Nach dem Packen gehört alles einem `sbuffer`. Außerdem passiert die Arbeit auf dem Thread des Aufrufers und nicht auf dem Strand des Clients, der für alle Aufrufe gemeinsam ist.]

#antwort(3)[Ein `with_timeout`, das `*this` verändert und `invocation &` zurückgibt, würde bei `kv::get("x").with_timeout(…)` eine Referenz auf ein Temporäres liefern. Das ginge zwar im selben Ausdruck gut, ließe sich aber leicht in eine baumelnde Referenz speichern. Mit `&&` entsteht ein neues Objekt, in das der Puffer verschoben wird. Das ist sicher und kostet nichts.]

#antwort(4)[Weil jede Methode die Map nur auf dem Strand des Speichers anfasst. `co_spawn(strand_, …, use_awaitable)` wechselt dorthin und danach zurück. Der Strand führt nie zwei Handler gleichzeitig aus, er ist die Sperre.]

#antwort(5)[Die msgid wird gleich gebraucht, um die Anfrage zu packen, und das Packen soll auf dem Thread des Aufrufers passieren, nicht auf dem Strand. Ein Atomic-Zähler macht das ohne Sperre möglich. `relaxed` genügt, weil nur die Eindeutigkeit zählt. Eine Reihenfolge gegenüber anderen Speicherzugriffen wird nicht gebraucht, und `fetch_add` ist auch mit `relaxed` atomar.]

#antwort(6)[Die Zone würde freigegeben, und `req.method` sowie `req.params` zeigten auf freien Speicher. Das wäre ein use-after-free, sobald der Handler seine Argumente umwandelt oder den Namen liest. Darum bekommt `handle_request` das Handle als Parameter.]

#antwort(7)[Zehn Bytes: `94` (Array mit 4 Elementen), `00` (Typ 0, Anfrage), `00` (msgid 0), `a3 61 64 64` (String „add“ mit 3 Bytes), `92 01 02` (Array mit den Argumenten 1 und 2).]

#antwort(8)[Ein `experimental::channel`, eine Promise oder ein eigener Completion Handler, der in der Tabelle gespeichert wird. Der Timer bringt die Frist schon mit, und der Abbruch durch den Aufrufer geht über den Cancellation Slot ganz von selbst an `async_wait`. Antwort, Frist und Abbruch kommen so an einem einzigen Wartepunkt zusammen, ohne eigenen Code für Abbruch und Lebensdauer.]

#antwort(9)[Die Antwort, wenn sie vor dem Fortsetzen der Coroutine eingetragen wurde. Der Handler des Timers steht dann vielleicht schon mit „Erfolg“ in der Warteschlange, und `cancel()` wirkt nicht mehr. Aber `complete()` hat `done` gesetzt, und `transact` prüft `done` zuerst. Das ist korrekt, weil das Ergebnis tatsächlich da ist. Es wäre falsch, eine vorhandene Antwort als Zeitüberschreitung zu melden.]

#antwort(10)[`now + timeout` wandelt `timeout` in die Einheit der Uhr um, meist Nanosekunden. Schon diese Umwandlung kann überlaufen, und Überlauf bei vorzeichenbehafteten Ganzzahlen ist undefiniertes Verhalten. Hinterher prüfen geht also nicht. Der Vergleich in Millisekunden rechnet nur mit Werten, die sicher passen.]

#antwort(11)[Weil alle Handler einer Verbindung auf deren Strand laufen. `send()` wird also nie gleichzeitig aufgerufen, und die Queue braucht keine Sperre. Die Queue sorgt dafür, dass immer nur ein `async_write` unterwegs ist.]

#antwort(12)[Weil schon eine Nachricht von msgpack-rpc ein Array mit vier Elementen ist. Mit einer kleineren Grenze würde jede Anfrage und jede Antwort abgelehnt. Kleinere Werte würden die Verbindung also unbrauchbar machen, statt sie zu schützen.]

#antwort(13)[Der Kopf allein schadet nicht: Der String wird referenziert, also prüft msgpack seine Grenze nicht, und der Unpacker wartet einfach auf die Daten. `receive()` zählt aber die verbrauchten Bytes plus die im Puffer wartenden (`pending`). Sobald diese Summe `max_message_size` überschreitet, wirft `receive()` `message_too_large` und die Verbindung wird geschlossen. Das passiert nach höchstens `max_message_size` Bytes, nicht erst nach 4 GiB.]

#antwort(14)[`parse_message` akzeptiert sie als gültige Antwort, `serve` findet weder `request` noch `notification` im Variant und ignoriert sie. Die Verbindung bleibt offen.]

#antwort(15)[Der Client hat seinen ganzen veränderlichen Zustand auf einem Strand. Der Server hat Zustand, der zu keinem einzelnen Strand gehört: die Liste der Verbindungen. In sie tragen sich Coroutinen auf vielen verschiedenen Strands ein und aus, und `stop()` kann von jedem Thread kommen.]

#antwort(16)[Keine über die Reihenfolge der Antworten. Jede Anfrage hat ihre eigene Coroutine, und ein Handler, der wartet, kann von einem späteren überholt werden. Garantiert ist nur, dass Handler derselben Verbindung nicht gleichzeitig laufen, weil sie sich einen Strand teilen. Die Zuordnung der Antworten macht die msgid.]

#antwort(17)[Im Lambda, das an `add_handler` geht. Es fängt den konkreten Handler-Typ ein, wird aber als `procedure_handler` gespeichert, also als `std::function` mit fester Signatur. `server_impl` kennt danach nur noch den Namen und diese Funktion: msgpack-Parameter hinein, `awaitable<sbuffer>` heraus. Signatur, Argumenttypen und Ergebnistyp stecken im Code, den das Lambda beim Übersetzen erzeugt hat.]

#antwort(18)[`invoke` ist eine Coroutine, und ihr Frame lebt länger als der Aufruf, der sie erzeugt hat. Referenzen auf den Handler oder auf das Tupel könnten baumeln, wenn der Handler über eine Kopie der `std::function` angesprochen wird oder das Tupel ein Temporäres ist. Per Wert bzw. als `shared_ptr` gehört beides dem Frame.]

#antwort(19)[`it->second(req.params)` wandelt die Argumente um, eifrig und mit möglichem `invalid_arguments`, und erzeugt das `awaitable` von `invoke`. `awaitable` ist aber lazy: Der Rumpf von `invoke` und damit der Handler läuft erst bei `co_await`. Ausnahmen des Handlers kommen deshalb aus dem `co_await`.]

#antwort(20)[Über die Leitung gehen `unknown_procedure` (4), `invalid_arguments` (5) und `procedure_failed` (6). Nur lokal entstehen `not_connected`, `protocol_error`, `message_too_large`, `invalid_result`, `timed_out` und `msgid_in_use`.]

#antwort(21)[Weil inzwischen schon eine neue Verbindung da sein kann. `attach` schließt die alte, und deren Leseschleife endet erst danach. Ohne die Prüfung würde sie die neue Verbindung des Clients zurücksetzen.]

#antwort(22)[Der Aufrufer fängt `boost::system::system_error` und vergleicht `e.code() == remote::error::unknown_procedure`. `e.what()` enthält zusätzlich die Meldung des Servers. Mit einem Callback-Token prüft er den `exception_ptr` und wirft ihn dafür neu.]

#antwort(23)[Die geweckte Coroutine würde sich mitten in der Schleife aus `pending_calls_` austragen und damit den Iterator der Schleife ungültig machen. Weil `complete()` nur den Timer abbricht, setzt Asio die Coroutine später fort, über die Warteschlange des Strands, wenn die Schleife fertig ist.]

#antwort(24)[`client_impl` lebt weiter, gehalten vom `self` der Aufruf-Coroutine und der Leseschleife. Die Verbindung hält die Leseschleife. Der Destruktor hat `close()` per `dispatch` geschickt. Die Leseschleife bemerkt das Schließen, wirft und lässt den Aufruf über `fail_pending_calls` scheitern, typischerweise mit `operation_aborted`. Wenn alle Coroutinen beendet sind, fällt der letzte `shared_ptr`, und `client_impl` wird zerstört.]

#antwort(25)[Der Server schließt die Verbindung, der Handler läuft vielleicht noch zu Ende, aber seine Antwort verwirft `send()` auf dem geschlossenen Socket. Der Client sieht das Ende der Verbindung in seiner Leseschleife, und der Aufruf scheitert mit einem Transportfehler wie `eof` oder `connection_reset`.]

#antwort(26)[`error_code` vergleicht die Kategorie über ihre Adresse. Gäbe es zwei Kategorie-Objekte, wären zwei Codes mit demselben Wert verschieden, und `ec == remote::error::timed_out` könnte fehlschlagen.]

#antwort(27)[So ist der Ablauf deterministisch und einfach zu debuggen. Es gibt genau einen Thread, und `run()` kehrt erst zurück, wenn das Ergebnis da ist. Fixture, Client und Server gehören dem Test-Thread. Mehrere Threads testet ein eigener Test gezielt („blocking calls can be made from many threads“).]

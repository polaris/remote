#import "../../vorlage.typ": *

// Helpers of this chapter.

// The window of a reader as a row of cells: items that arrived and wait (filled), items taken
// since the reader last granted credit (grey), items the other side may still send (outlined).
#let fenster(gepuffert, verbraucht, offen) = {
  let zelle(fuellung, rand) = box(width: 3.4mm, height: 3.4mm, fill: fuellung, stroke: 0.6pt + rand, radius: 0.6pt)
  box(stack(dir: ltr, spacing: 1.2pt,
    ..range(gepuffert).map(i => zelle(farbe.stream.lighten(35%), farbe.stream)),
    ..range(verbraucht).map(i => zelle(luma(205), luma(120))),
    ..range(offen).map(i => zelle(white, farbe.stream)),
  ))
}

// One message on the wire: a line of text, then its bytes.
#let leitung(titel, ..felder) = block(above: 0pt, below: 9pt, breakable: false, {
  text(size: 8.5pt, weight: "semibold", titel)
  v(-3pt)
  bytes(..felder)
})

= Streams <kap-streams>

Ein Aufruf liefert ein Ergebnis. Manche Prozeduren haben mehr zu liefern: die Zeilen einer Datei, die Treffer einer Suche, Messwerte, solange sie anfallen. Alles in einem Ergebnis zu sammeln, kostet Speicher auf beiden Seiten und lässt den Aufrufer warten, bis das letzte Stück fertig ist. Seit 0.4.0 kann eine Prozedur ihre Ergebnisse deshalb als _Stream_ liefern: Element für Element, während der Handler sie erzeugt, und nur so schnell, wie der Leser sie abnimmt.

Dieses Kapitel beschreibt die Teile eines Streams: den Generator, mit dem ein Handler die Elemente erzeugt (@kap-streams-generator), die schreibende Seite, die sie versendet (@kap-streams-schreiber), den Kredit, mit dem der Leser das Tempo bestimmt (@kap-streams-kredit), und die lesende Seite (@kap-streams-leser). Auf der Leitung ist ein Stream ein Aufruf mit Benachrichtigungen dazwischen. Sitzung, Nachrichten-IDs und Abbruch funktionieren deshalb wie in @kap-sitzung beschrieben; hier geht es um das, was hinzukommt.

== Ein Stream von außen <kap-streams-aussen>

Eine Stream-Prozedur unterscheidet sich in der Deklaration nur durch ihren Ergebnistyp `remote::stream<T>`. Ihr Handler gibt einen `remote::generator` zurück, eine Coroutine, die die Elemente mit `co_yield` abgibt. Der Aufrufer öffnet den Stream mit `open` und liest ihn mit `async_next`:

#auszug("README.md", "inline constexpr remote::procedure<\"count\", remote::stream<int>(int)> count;", zeilen: 13)

`async_next` liefert ein `std::optional<T>`: das nächste Element oder, wenn der Stream zu Ende ist, keines. `next()` wartet blockierend, wie `call` neben `async_call`. Ein Peer öffnet Streams genauso wie ein Client (@kap-peer-lebensdauer). Dieses Kapitel nennt die Seite, die liest, den _Leser_ und die andere den _Schreiber_, gleich ob Client oder Server.

Was nicht passt, weist schon der Compiler ab:

- `procedure` verlangt mit dem Concept `procedure_result`, dass die Elemente einen Typ haben, den msgpack serialisieren kann und der seine Daten besitzt (`owning_value`), wie ein gewöhnliches Ergebnis. Ein Stream als Argument übersetzt nicht.
- `add_procedure` nimmt für eine Stream-Prozedur nur einen Handler, der einen `generator<U>` liefert oder ein Awaitable davon, wobei `U` in `T` konvertierbar sein muss. Dafür hat `serves_result`, das prüft, ob ein Handler eine Prozedur bedient (@kap-server-typloeschung), zwei Spezialisierungen: `serves_result<stream<T>, Value>` ist immer falsch, `serves_result<stream<T>, generator<U>>` wahr, wenn `U` in `T` konvertierbar ist (#ort("include/remote/detail/handler.h", "struct serves_result<stream<T>, generator<U>>")). Ein Stream wird also von nichts bedient außer einem passenden Generator.
- `async_call`, `call` und `notify` weisen Stream-Prozeduren mit einem `static_assert` ab (#ort("include/remote/client.h", "a stream procedure is called with open()")). Ein Stream wird nur mit `open` gelesen.

@abb-stream-ueberblick zeigt die Teile, die ein Stream auf beiden Seiten berührt. Beim Leser gehört der Zustand des Streams, `stream_state`, dem Griff des Nutzers und, solange der Stream registriert ist, der Sitzung, die die ankommenden Elemente dort ablegt. Beim Schreiber treibt die Coroutine, die den Aufruf bedient, den Generator an und sendet seine Elemente, sobald der Leser Platz hat.

#figure(
  diagram(
    spacing: (12mm, 9mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, -0.75), text(weight: "bold", fill: farbe.akzent)[Leser], stroke: none),
    node((3, -0.75), text(weight: "bold", fill: farbe.akzent)[Schreiber], stroke: none),
    node((0, 0), align(center)[*`stream<T>`* \ #klein[Griff des Nutzers: `async_next`, `close`]], name: <st>, fill: hell(farbe.nutzer), width: 40mm),
    node((0, 1), align(center)[*`stream_state`* \ #klein[`pending_call`, `stream_buffer`]], name: <ss>, fill: hell(farbe.stream), width: 40mm),
    node((0, 2), align(center)[*`session`* \ #klein[`calls_`: msgid → Stream]], name: <ls>, fill: hell(farbe.sitzung), width: 40mm),
    node((3, 2), align(center)[*`session`* \ #klein[`incoming_`: msgid → `incoming_call` \ mit `credit`]], name: <ws>, fill: hell(farbe.sitzung), width: 40mm),
    node((3, 1), align(center)[*`serve_request`* \ #klein[`invoke_stream`, `send_items`]], name: <sr>, fill: hell(farbe.sitzung), width: 40mm),
    node((3, 0), align(center)[*`generator<U>`* \ #klein[Körper des Handlers]], name: <g>, fill: hell(farbe.stream), width: 40mm),
    edge(<st>, <ss>, "-|>"),
    edge(<ls>, <ss>, "-|>", klein[solange registriert], label-side: left),
    edge(<ls>, <ws>, "-|>", bend: 16deg, stroke: 0.9pt + farbe.stream, klein[Anfrage + Kredit, `remote.credit`, `remote.cancel`]),
    edge(<ws>, <ls>, "-|>", bend: 16deg, stroke: 0.9pt + farbe.stream, klein[`remote.item`, Antwort]),
    edge(<ws>, <sr>, "-|>", klein[startet], label-side: left),
    edge(<sr>, <g>, "-|>", klein[`next()`], label-side: left),
  ),
  placement: auto,
  caption: [Die Teile eines Streams. Pfeile zwischen den Sitzungen sind Nachrichten, die übrigen Besitz oder Aufrufe.],
) <abb-stream-ueberblick>

=== Auf der Leitung

Ein Stream besteht aus fünf Arten von Nachrichten (@abb-stream-leitung):

+ Die Anfrage, wie bei jedem Aufruf `[0, msgid, Name, params]`. Direkt dahinter, im selben Puffer, `remote.credit [msgid, Fenster]`: der erste Kredit.
+ Je Element eine Benachrichtigung `remote.item [msgid, Wert]` vom Schreiber zum Leser.
+ Weiterer Kredit `remote.credit [msgid, Anzahl]`, sobald der Leser Elemente abgenommen hat.
+ Die Antwort, mit `nil` als Ergebnis, wenn der Stream vollständig ist, sonst mit einem Fehler. Sie beendet den Stream und gibt die Nachrichten-ID frei.
+ `remote.cancel [msgid]`, wenn der Leser den Stream aufgibt. Die Antwort kommt trotzdem.

Die Namen mit dem Präfix `remote.` sind für solche Erweiterungen reserviert (@kap-protokoll-erweiterungen). Kredit, Elemente und Abbruch sind Benachrichtigungen, damit andere Implementierungen sie ignorieren können; für sie bleibt die Anfrage eine gewöhnliche Anfrage, die sie beantworten oder mit einem Fehler ablehnen.

#figure(
  align(left, {
    leitung([Anfrage `count(3)` mit msgid 7, Kopf (Leser → Schreiber)],
      ("94", [Array, 4]), ("00", [Anfrage]), ("07", [msgid 7]), ("a5 63 6f 75 6e 74", [str `"count"`]))
    leitung([… und ihre Nutzlast: die Argumente, dahinter der erste Kredit als zweite Nachricht],
      ("91 03", [params `[3]`], farbe.api), ("93", [Array, 3]), ("02", [Benachr.]), ("ad 72 65 …", [str `"remote.credit"`]),
      ("92", [Array, 2]), ("07", [msgid 7]), ("10", [16 Elemente], farbe.stream))
    leitung([Element (Schreiber → Leser): Kopf von `pack_item_header`, dahinter das Element],
      ("93", [Array, 3]), ("02", [Benachr.]), ("ab 72 65 …", [str `"remote.item"`]), ("92", [Array, 2]), ("07", [msgid 7]),
      ("2a", [Element 42], farbe.stream))
    leitung([Ende (Schreiber → Leser): die Antwort],
      ("94", [Array, 4]), ("01", [Antwort]), ("07", [msgid 7]), ("c0", [error `nil`]), ("c0", [result `nil`], farbe.stream))
  }),
  kind: image,
  placement: auto,
  caption: [Anfrage mit erstem Kredit, Element und Ende eines Streams, mit dem voreingestellten Fenster von 16 Elementen. Violett sind die Argumente, pink, was der Stream an Daten trägt.],
) <abb-stream-leitung>

Weiterer Kredit hat dieselbe Form wie der erste, mit der Anzahl statt des Fensters; `remote.cancel` trägt nur die msgid. Zwei Einzelheiten fallen auf. Die Anfrage und der erste Kredit sind zwei Nachrichten in _einer_ Nutzlast: msgpack-Werte begrenzen sich selbst, also kann der Kredit einfach hinter den Argumenten stehen. Warum beide zusammen hinausgehen müssen, erklärt @kap-streams-kredit. Und der Kopf eines Elements endet mitten im Array `[msgid, Wert]`: `pack_item_header` öffnet das Array mit zwei Elementen und schreibt nur die msgid, das Element folgt als Nutzlast, so wie es serialisiert wurde. Die Verbindung schreibt beide Teile ohne Kopie in einem sammelnden Schreiben (@kap-verbindung-senden).

#entscheidung(
  [Ein Stream ist ein Aufruf mit Benachrichtigungen dazwischen],
  lage: [Ein Stream braucht eine Kennung für seine Elemente, ein Ende, einen Weg für Fehler und einen zum Aufgeben. msgpack-rpc kennt nur Anfragen, Antworten und Benachrichtigungen.],
  optionen: [(a) Ein neuer Nachrichtentyp neben 0, 1 und 2. Schon `remote` selbst hält einen unbekannten Typ für einen Protokollfehler und beendet die Verbindung. (b) Jedes Element als eigene Antwort auf dieselbe Anfrage. Das bricht die Regel „eine Antwort je Anfrage“; in `remote` gibt schon die erste Antwort die Nachrichten-ID frei (@kap-sitzung-ausgehend). (c) Eine gewöhnliche Anfrage, deren Antwort den Stream beendet, und dazwischen Benachrichtigungen mit reservierten Namen für Elemente und Kredit.],
  wahl: [(c). Was ein Aufruf schon hat, gilt für den Stream mit: die Nachrichten-ID, die bis zur Antwort belegt bleibt, sodass kein spätes Element einen anderen Stream trifft; Fehler wie `unknown_procedure` oder `procedure_failed` in der Antwort; `remote.cancel` zum Aufgeben; der Platz unter den Aufrufen in Bearbeitung. Eine Implementierung ohne Streams sieht eine Anfrage, die sie beantworten kann, und Benachrichtigungen, die sie ignorieren darf.],
  beleg: [#ort("src/protocol.cpp", "unknown message type"), #ort("src/session.cpp", "void session::start_stream("), #ort("src/session.cpp", "void session::on_item("). Tests: „streams that the other side does not serve fail at their first item“, „streams on one connection are read independently“.],
)

=== Ein Stream im Ablauf

@abb-stream-sequenz zeigt einen ganzen Stream mit einem Fenster von vier Elementen. Der Leser öffnet `count(6)`; Anfrage und Kredit gehen zusammen hinaus. Der Schreiber erzeugt vier Elemente und sendet sie, erzeugt das fünfte und muss warten: Sein Kredit ist verbraucht. Erst als der Leser zwei Elemente abgenommen hat, gewährt er zwei neue, und der Rest fließt. Die Antwort beendet den Stream; danach schickt der Leser keinen Kredit mehr, obwohl er weiter Elemente abnimmt. Die folgenden Abschnitte erklären jeden dieser Schritte im Code.

#figure(
  sequenz(
    (([Leser], farbe.nutzer), ([Sitzung des Lesers], farbe.sitzung), ([Sitzung des Schreibers], farbe.sitzung), ([Generator], farbe.stream)),
    (
      (0, 1, [`client.open(count(6))`]),
      (1, 2, [Anfrage + `credit [7, 4]`], farbe.transport),
      (2, 3, [Handler liefert Generator; `next()`]),
      (3, 2, [`co_yield` 0, 1, 2, 3]),
      (2, 1, [`item [7, 0]` … `item [7, 3]`], farbe.stream),
      (3, 2, [`co_yield 4`]),
      (2, 2, [Kredit 0: Element 4 wartet], farbe.stream),
      (1, 0, [`async_next` → 0, dann → 1]),
      (1, 2, [`credit [7, 2]`], farbe.stream),
      (2, 1, [`item [7, 4]`], farbe.stream),
      (3, 2, [`co_yield 5`]),
      (2, 1, [`item [7, 5]`], farbe.stream),
      (3, 2, [Körper endet]),
      (2, 1, [`[1, 7, nil, nil]`], farbe.transport),
      (1, 1, [msgid 7 frei; kein Kredit mehr], farbe.sitzung),
      (1, 0, [→ 2, 3, 4, 5, dann `nullopt`]),
    ),
    breite: 3.9,
    abstand: 0.6,
  ),
  placement: auto,
  caption: [Ein Stream mit Fenster 4: `count(6)` mit msgid 7. Der Generator läuft dem Kredit höchstens ein Element voraus.],
) <abb-stream-sequenz>

== Der Generator <kap-streams-generator>

Der Handler einer Stream-Prozedur liefert einen `remote::generator<U>`. Ein Generator ist eine Coroutine, deren Körper Elemente mit `co_yield` abgibt und dazwischen anhält. Was eine Coroutine tut, wenn sie beginnt, anhält, einen Wert abgibt oder endet, bestimmt ihr Promise-Typ (@kap-grundlagen-coroutinen). `generator<T>` bringt seinen eigenen mit, `generator<T>::promise_type`. Der Compiler legt ihn in den Rahmen jeder Coroutine, die `generator<T>` zurückgibt, und `get_return_object` baut daraus das Generator-Objekt, das ein `std::coroutine_handle` auf diesen Rahmen hält.

#auszug("include/remote/generator.h", "        // Lazy: the body does not run until the first item is asked for.", bis: "std::suspend_never await_transform(U &&) = delete;", markiert: ("initial_suspend()", "final_suspend()", "current_.emplace", "await_transform(U &&) = delete;"))

Jedes Mitglied hat einen Grund:

- *`initial_suspend`* hält an, bevor der Körper beginnt: Der Generator ist _träge_ (lazy). Der Handler gibt ihn zurück, ohne dass ein Element entsteht; der Körper läuft erst, wenn das erste verlangt wird (Test „generators run only when an item is asked for“). So entsteht kein Element, bevor der Stream es senden kann.
- *`yield_value`* legt das Element in `current_`, ein `std::optional<T>`, und hält an. Es kopiert oder verschiebt das Element sofort, denn ein Temporärobjekt wie in `co_yield text.substr(…)` stirbt am Ende des `co_yield`-Ausdrucks, also bevor jemand das Element abholt. Der Constraint `std::constructible_from<T, U>` lässt alles zu, woraus sich ein `T` bauen lässt (Test „generators yield what converts to their items“).
- *`final_suspend`* hält auch am Ende an. Der Rahmen bleibt bestehen, bis der Generator ihn zerstört, und `done()` sagt, dass der Körper fertig ist. Liefe die Coroutine am Ende einfach aus, zerstörte sie ihren Rahmen selbst, und das Handle im Generator zeigte ins Leere.
- *`unhandled_exception`* hebt eine Ausnahme, die den Körper verlässt, in `error_` auf. Danach steht die Coroutine an `final_suspend`, und `next()` wirft die Ausnahme genau einmal weiter (Test „generators rethrow what escapes their body, then end“).
- *`await_transform`* ist gelöscht. Der Compiler ruft es für jedes `co_await` im Körper auf, also übersetzt ein `co_await` im Körper eines Generators nicht. Warum, begründet die Entscheidung am Ende dieses Abschnitts.

Abgeholt werden die Elemente mit `next()`:

#auszug("include/remote/generator.h", "    std::optional<T> next() {", markiert: ("handle_.resume();",))

`resume()` setzt den Körper fort und kehrt zurück, sobald er wieder anhält, an einem `co_yield` oder am Ende. Danach gibt es drei Fälle: Eine aufgehobene Ausnahme wird geworfen, ein beendeter Körper liefert `std::nullopt`, sonst wird das Element aus `current_` herausgeschoben. Der Körper läuft also _synchron_ im Aufruf von `next()`, auf dem Thread, der `next()` aufruft. Ein Generator hat keinen Executor und wartet auf nichts; er ist Code, der in Schritten läuft. @abb-generator zeigt seine Zustände.

#figure(
  diagram(
    spacing: (18mm, 11mm),
    node-stroke: 0.7pt,
    node-inset: 6pt,
    node-corner-radius: 8pt,
    edge-stroke: 0.8pt,
    node((0, 0), align(center)[*bereit* \ #klein[an `initial_suspend`]], name: <bereit>, fill: hell(farbe.stream)),
    node((1, 0), align(center)[*läuft* \ #klein[im Aufruf von `next()`]], name: <laeuft>, fill: hell(farbe.stream)),
    node((2, 0), align(center)[*wartet* \ #klein[an einem `co_yield`, \ Element in `current_`]], name: <wartet>, fill: hell(farbe.stream)),
    node((1, 1), align(center)[*fertig* \ #klein[an `final_suspend`, \ `done()` ist wahr]], name: <fertig>, fill: hell(farbe.stream)),
    node((2, 1), align(center)[*zerstört* \ #klein[Rahmen und \ lokale Variablen]], name: <weg>, fill: hell(farbe.nutzer)),
    edge(<bereit>, <laeuft>, "-|>", klein[`next()`]),
    edge(<laeuft>, <wartet>, "-|>", klein[`co_yield x`]),
    edge(<wartet>, <laeuft>, "-|>", bend: 45deg, klein[`next()`]),
    edge(<laeuft>, <fertig>, "-|>", klein[Ende oder \ Ausnahme], label-side: right),
    edge(<wartet>, <weg>, "--|>", klein[`~generator`], label-side: left),
    edge(<fertig>, <weg>, "--|>", klein[`~generator`], label-side: right),
  ),
  placement: auto,
  caption: [Die Zustände eines Generators. Zerstören lässt er sich in jedem Zustand; an einem `co_yield` laufen dabei die Destruktoren der lokalen Variablen. `next()` auf einem fertigen Generator liefert nichts, ohne ihn fortzusetzen.],
) <abb-generator>

Der Generator besitzt seinen Rahmen. Er lässt sich verschieben, nicht kopieren, und ein verschobener Generator liefert nichts mehr, wie ein default-konstruierter (Tests „generators move their body along“, „default-constructed generators yield nothing“). Sein Destruktor zerstört den Rahmen, auch mitten im Körper: Hält der Körper an einem `co_yield`, laufen die Destruktoren seiner lokalen Variablen, als verließe er ihren Block (Test „destroying a generator that has not ended destroys its local variables“). Darauf beruht das Aufgeben eines Streams. Die schreibende Seite zerstört den Generator, und was sein Körper hält, eine offene Datei etwa, gibt RAII frei (@kap-streams-schreiber).

Ein Generator kann nicht warten. Muss ein Handler etwas abwarten, bevor er Elemente erzeugen kann, gibt er ein Awaitable des Generators zurück, `boost::asio::awaitable<remote::generator<T>>`. `callable_for` packt das Awaitable aus, bevor `serves_result` den Typ prüft (@kap-server-typloeschung). Die Testprozedur `gated_count` wartet so auf ein Signal und liefert dann den Generator:

#auszug("tests/test_stream.cpp", "        server.add_procedure(api::gated_count,", bis: "        });")

#entscheidung(
  [Ein synchroner Generator statt eines asynchronen],
  lage: [Ein Handler soll viele Elemente erzeugen, eines nach dem anderen und nur so schnell, wie der Leser sie abnimmt. Das Warten auf Kredit und das Senden gehören zur Sitzung und laufen auf ihrem Strand.],
  optionen: [(a) Der Handler bekommt ein Objekt zum Schreiben und ruft für jedes Element `co_await sink.send(x)`. Kredit, Abbruch und Verbindungsende erreichten dann den Code des Nutzers. (b) Ein asynchroner Generator, dessen Körper `co_yield` und `co_await` mischt. Er braucht einen Executor, eine eigene Behandlung des Abbruchs und einen deutlich größeren Promise-Typ. (c) `std::generator`: erst ab C++23, das Projekt baut mit C++20. (d) Ein eigener synchroner Generator, den die Sitzung zieht.],
  wahl: [(d). `generator.h` hat rund 130 Zeilen mit Kommentaren, und das Ziehen passt zum Kredit: Die Sitzung verlangt das nächste Element erst, wenn sie das vorige gesendet hat, also läuft der Körper höchstens ein Element voraus. Kredit, Senden und Abbruch bleiben im Code der Sitzung; Aufgeben heißt Zerstören, und RAII räumt auf. Der Preis: Zwischen zwei Elementen kann der Körper nicht warten, und jeder Schritt hält den Strand der Verbindung oder den Executor des Handlers, bis er das nächste Element abgibt. Wer vorher warten muss, gibt ein Awaitable des Generators zurück; wer lange rechnet, registriert den Handler mit einem Executor (@kap-streams-schreiber).],
  beleg: [#ort("include/remote/generator.h", "std::suspend_never await_transform(U &&) = delete;"), #ort("CMakeLists.txt", "cxx_std_20"). Tests: „generators run only when an item is asked for“, „destroying a generator that has not ended destroys its local variables“, „generators of handlers on an executor of their own run there“.],
)

== Die schreibende Seite <kap-streams-schreiber>

Auf der Seite, die eine Stream-Prozedur anbietet, beginnt ein Stream wie jeder Aufruf: Die Sitzung legt einen `incoming_call` an, startet die Coroutine `serve_request`, sucht den Handler in der Handler-Tabelle und wartet auf das Awaitable, das der Eintrag liefert (@kap-sitzung-eingehend). Den Eintrag hat `make_handler` gebaut; es erkennt an `is_stream<Result>`, dass es `invoke_stream` statt `invoke` einsetzen muss:

#auszug("include/remote/detail/handler.h", "invoke_stream(Handler *handler, context *ctx, Tuple arguments) {", davor: 1, markiert: ("if (ctx->is_notification()) {",))

Drei Dinge entscheidet `invoke_stream`:

- Eine Benachrichtigung hat niemanden, der die Elemente liest. `invoke_stream` gibt sofort zurück, und der Handler läuft gar nicht (Test „notifications of stream procedures do not run their handlers“). `remote` selbst sendet solche Benachrichtigungen nie, da `notify` für Stream-Prozeduren nicht übersetzt; sie kämen von einer anderen Implementierung.
- Der Handler darf den Generator direkt oder als Awaitable liefern; `if constexpr` wählt zur Übersetzungszeit.
- Die Argumente sind ein Parameter von `invoke_stream` und leben in dessen Rahmen, bis `send_items` fertig ist. `call_handler` übergibt sie dem Handler als Referenzen auf die Elemente dieses Tupels.

Darum darf ein Generator auf die Argumente seines Aufrufs verweisen. Die Testprozedur `words` zerlegt einen Text mit dem Generator `split(const std::string &text)`, ohne ihn zu kopieren (#ort("tests/test_stream.cpp", "remote::generator<std::string> split(const std::string &text) {")); ihr Handler `[](const std::string &text) { return split(text); }` reicht die Referenz weiter (Test „generators may refer to the arguments of their call“). @abb-stream-rahmen zeigt, warum die Referenz gültig bleibt: Jede Coroutine wartet auf die nächste innere, also lebt jeder Rahmen, bis der innere fertig ist. Der Generator gehört dem Rahmen von `send_items` und stirbt mit ihm, bevor der Rahmen von `invoke_stream` mit den Argumenten endet.

#figure(
  diagram(
    spacing: (8mm, 7mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0), align(left)[*`serve_request`* \ #klein[hält den `incoming_call` und damit den Kontext]], name: <a>, fill: hell(farbe.sitzung), width: 66mm),
    node((0, 1), align(left)[*`invoke_stream`* \ #klein[hält die Argumente: `std::tuple<std::string>`]], name: <b>, fill: hell(farbe.sitzung), width: 66mm),
    node((0, 2), align(left)[*`send_items`* \ #klein[hält den `generator<std::string>`]], name: <c>, fill: hell(farbe.sitzung), width: 66mm),
    node((0, 3), align(left)[*Rahmen des Generators* \ #klein[Körper von `split`: `const std::string &text`, `start`]], name: <d>, fill: hell(farbe.stream), width: 66mm),
    edge(<a>, <b>, "-|>", klein[`co_await`], label-side: left),
    edge(<b>, <c>, "-|>", klein[`co_await`], label-side: left),
    edge(<c>, <d>, "-|>", klein[besitzt; `next()`], label-side: left),
    edge(<d>, (1, 3), (1, 1), <b>, "--|>", stroke: 0.9pt + farbe.stream, klein[`text` verweist \ ins Tupel], label-side: right, label-pos: 0.5),
  ),
  placement: auto,
  caption: [Die Rahmen hinter einem Stream, von außen nach innen. Die Argumente in `invoke_stream` überdauern den Generator, der auf sie verweist.],
) <abb-stream-rahmen>

#vorsicht[Das gilt nur, solange die Referenz bis ins Tupel reicht. Nimmt der Handler sein Argument als Wert, etwa `[](std::string text) { return split(text); }`, ist `text` eine Kopie im Handler, die mit seiner Rückkehr stirbt, und der Generator verweist ins Leere. Allgemein zu Coroutinen und Referenzparametern: @kap-lebensdauer-coroutinen.]

=== Elemente senden

Den eigentlichen Stream treibt `send_items`:

#auszug("include/remote/detail/handler.h", "send_items(context *ctx, generator<U> items) {", davor: 1, markiert: ("items.next();", "co_await wait_for_credit(ctx);", "send_item(ctx, std::move(packed));"))

Die Reihenfolge in der Schleife ist gewählt: erst das Element erzeugen und serialisieren, dann auf Kredit warten, dann senden. So endet oder scheitert ein Stream, sobald der Körper es tut. Wartete die Schleife zuerst auf Kredit, bliebe ein Körper, der gleich enden oder werfen würde, beim leeren Fenster stehen, und die Antwort käme erst, wenn der Leser wieder Platz gewährt. Der Preis ist ein Element Vorlauf: Bei einem Fenster von $n$ Elementen hat der Generator $n + 1$ erzeugt, bevor er auf den ersten Nachschub wartet (@tab-kredit-zaehler).

`pack_item<T>` serialisiert das Element sofort, und zwar als `T`: Liefert der Generator `const char *` für einen `stream<std::string>`, entsteht zuerst ein `std::string` (`const T value = item;`), der dann serialisiert wird (Test „the items that a generator yields convert to those of its stream“). So steht auf der Leitung immer der deklarierte Typ. Am Ende liefert `send_items` `end_of_stream()`, ein serialisiertes `nil`. `serve_request` behandelt es wie das Ergebnis jedes Handlers und sendet `[1, msgid, nil, nil]`.

Kredit nimmt `wait_for_credit`. Der Kredit des Schreibers steht im `incoming_call`, als `std::uint64_t credit`:

#auszug("src/session.cpp", "boost::asio::awaitable<void> wait_for_credit(context *ctx) {", markiert: ("if (call.cancelled) {", "if (call.credit > 0 && unwritten < owner->stream_window()) {", "--call.credit;"))

Der Abbruch wird _vor_ dem Kredit geprüft. Ein Leser, der aufgegeben hat, will keine Elemente mehr, auch wenn noch Kredit übrig ist (Test „a cancelled call sends no more items, even with room left“: Kredit und `remote.cancel` kommen direkt hintereinander, und es geht kein Element mehr hinaus). Danach braucht der Stream zweierlei: Kredit und Platz in seinem eigenen Fenster für ungeschriebene Elemente (@kap-streams-schreibfenster). Fehlt eines davon, wartet er in `await_credit`, solange seine Sitzung besteht (#ort("src/session.cpp", "boost::asio::awaitable<void> session::await_credit(")). Das Warten folgt demselben Muster wie bei einem ausgehenden Aufruf (@kap-client-timer): ein Timer, der nie abläuft, als Signal. `on_credit` bricht sein Warten ab, ebenso das letzte geschriebene Element des Streams und ein Abbruch des Aufrufs, der über den Cancellation Slot der Coroutine ankommt. Wegen `as_tuple` wirft das Warten dabei nicht; die Schleife in `wait_for_credit` sieht danach selbst nach, ob abgebrochen wurde und ob es weitergehen kann. Der Timer entsteht erst beim ersten Warten, denn ein Stream, dessen Leser immer Platz hat, braucht keinen. Fehlt dem Stream Kredit, zählt `await_credit` ihn vor dem Warten in `credit_waiters_` und weckt mit `wake_reader` eine Leseschleife, die am Limit pausiert; warum, erklärt @kap-streams-kredit.

Kredit kommt mit `remote.credit`. `on_credit` sucht den `incoming_call` unter der msgid, addiert die Anzahl und weckt den wartenden Stream (#ort("src/session.cpp", "void session::on_credit(")). Kredit für eine unbekannte Nachrichten-ID ist nicht falsch, nur zu spät: Der Stream ist schon beantwortet. Die Summe sättigt bei ihrem Maximum. Ein Überlauf würde den Kredit auf einen kleinen Wert zurückwerfen; eine Gegenseite, die mehr gewährt, als sie je abnehmen könnte, gewinnt damit nichts.

`send_item` setzt die Nachricht aus dem Kopf von `pack_item_header` und dem serialisierten Element zusammen und gibt ihr das Token für ungeschriebene Elemente mit (@kap-streams-schreibfenster). Ist die Sitzung schon fort, verwirft es das Element; der Stream endet dann beim nächsten Warten auf Kredit, denn das Ende der Verbindung bricht alle eingehenden Aufrufe ab (@kap-sitzung-ende). Die Antwort am Ende trägt, wie jede Antwort, den Platz des Aufrufs unter den Aufrufen in Bearbeitung (@kap-sitzung-gegendruck). Ein Stream belegt also einen Platz, vom Eintreffen der Anfrage, bis sein Ende geschrieben ist, gleich wie lange er dauert.

=== Fehler und Abbruch

- Wirft der Körper oder der Handler, verlässt die Ausnahme `send_items` und `invoke_stream`. `serve_request` fängt sie und antwortet mit `procedure_failed` und dem Text der Ausnahme. Die Elemente davor sind schon unterwegs: Der Leser bekommt sie, dann den Fehler (Test „a generator that throws fails its stream after the items before it“).
- Passen die Argumente nicht, scheitert der Stream mit `invalid_arguments`, bevor der Handler läuft; bietet die Seite die Prozedur nicht an, mit `unknown_procedure` (Test „streams that the other side does not serve fail at their first item“).
- Gibt der Leser auf (`remote.cancel`) oder endet die Verbindung, wirft `wait_for_credit` spätestens beim nächsten Warten `operation_aborted`. Der Rahmen von `send_items` endet, mit ihm der Generator, und sein Körper wird an seinem `co_yield` zerstört (Tests „giving up on a stream destroys its generator on the other side“, „generators are destroyed when their connection closes“). Eine Antwort geht trotzdem hinaus, damit die Nachrichten-ID beim Leser frei wird (@kap-sitzung-abbruch).

=== Handler auf einem eigenen Executor

Ein synchroner Handler kann mit einem Executor registriert werden, damit er nicht auf dem Strand der Verbindung läuft (@kap-server-executor). Für eine Stream-Prozedur setzt `make_handler_on` dann `invoke_stream_on` ein, eine Abwandlung von `invoke_stream` (#ort("include/remote/detail/handler.h", "invoke_stream_on(boost::asio::any_io_executor executor")). Der Handler und jeder Schritt des Generators gehen mit `co_spawn` auf den Executor; die Coroutine selbst kehrt danach auf den Strand zurück, denn eine Coroutine setzt immer auf ihrem eigenen Executor fort. Dort wartet sie auf Kredit und sendet. Ein langer Schritt hält so den Executor auf, nicht die Verbindung. Der Test „generators of handlers on an executor of their own run there“ zählt bei drei Elementen vier Schritte auf dem Thread-Pool: den Handler und drei Schritte des Generators, jeden vor seinem `co_yield`. Der Generator selbst liegt im Rahmen dieser Coroutine und wird auf dem Strand zerstört. Wie bei `invoke_on` wird der Cancellation Slot des Aufrufs nicht weitergegeben: Ein laufender Schritt lässt sich ohnehin nicht unterbrechen.

== Kredit <kap-streams-kredit>

Ein Generator erzeugt Elemente, sobald man ihn fragt, und ein schneller Generator überholt einen langsamen Leser mühelos. Irgendwo müssen die Elemente dann warten. Der Kredit legt fest, wo und wie viele: beim Leser, höchstens so viele, wie sein Fenster fasst (`options::stream_window`, voreingestellt 16, #ort("include/remote/options.h", "std::size_t stream_window = 16;")).

#entscheidung(
  [Kredit statt Gegendruck über TCP],
  lage: [Ein Generator kann schneller erzeugen, als der Leser abnimmt. Ohne Grenze stauen sich die Elemente im Speicher des Schreibers oder des Lesers.],
  optionen: [(a) Den Gegendruck von TCP nutzen: Der Leser liest nicht weiter, wenn sein Puffer voll ist; das Empfangsfenster von TCP schließt sich, und die Schreibvorgänge des Schreibers stocken. (b) Kredit je Stream: Der Leser gewährt ausdrücklich Platz, und der Schreiber sendet nur, was gewährt ist.],
  wahl: [(b). Gegen (a) spricht dreierlei. Die Verbindung gehört allen Aufrufen und Streams beider Richtungen; hörte der Leser für einen langsamen Stream auf zu lesen, stünden auch alle anderen still, die Antworten auf seine eigenen Aufrufe eingeschlossen, und die braucht er, um weiterzukommen (@kap-sitzung-gegendruck). Zweitens wartet `connection::send` nicht: Es hängt die Nachricht an die Warteschlange und kehrt zurück. Ein stockendes TCP hielte also nicht den Generator an, sondern ließe die Warteschlange wachsen. Drittens erreicht der Gegendruck den Generator nur auf Umwegen, der Kredit dagegen genau an der Stelle, an der er das nächste Element sendet. Der Preis sind zusätzliche Nachrichten, gebündelt, und eine Regel, deren Bruch ein Protokollfehler ist. Dass ein Leser mehr Kredit gewähren kann, als er liest, fängt seit nach 0.4.0 ein zweites Fenster beim Schreiber ab (E65, @kap-streams-schreibfenster).],
  beleg: [#ort("src/connection.cpp", "queue_.push_back(std::move(outgoing));"), #ort("src/session.cpp", "boost::asio::awaitable<void> wait_for_credit(context *ctx) {"). Tests: „the other side produces only as many items as the reader has room for“, „streams on one connection are read independently“.],
)

=== Die Zähler

Der Leser führt für jeden Stream einen `stream_buffer`:

#auszug("include/remote/detail/call.h", "struct stream_buffer {", davor: 2)

- `items`: Elemente, die angekommen und noch nicht abgenommen sind.
- `outstanding`: so viele Elemente darf der Schreiber noch senden. Das ist Kredit, den der Leser gewährt hat und für den noch kein Element angekommen ist; Elemente, die gerade unterwegs sind, zählen mit.
- `consumed`: Elemente, die der Leser abgenommen hat, seit er zuletzt Kredit gewährt hat.

Der Schreiber führt einen einzigen Zähler, `incoming_call::credit`: wie viele Elemente er noch senden darf. Wenn keine Nachricht unterwegs ist, gleicht er `outstanding` beim Leser.

Beim Leser gilt für jeden Stream: `items.size() + outstanding + consumed` ist gleich dem Fenster. Die Gleichung steht nicht im Code, sie folgt aus vier Stellen, die je eine Größe in eine andere verschieben: `start_stream` setzt `outstanding` auf das Fenster, `on_item` verschiebt ein Element von `outstanding` nach `items`, `poll` eines von `items` nach `consumed`, und `grant_credit` schiebt `consumed` zurück nach `outstanding`. Darum puffert der Leser nie mehr als ein Fenster, und mehr kann auch nicht unterwegs sein.

Der erste Kredit reist mit der Anfrage:

#auszug("src/session.cpp", "void session::start_stream(", markiert: ("params.write(credit.data(), credit.size());", "call.stream->outstanding = stream_window_;"))

`start_stream` gleicht `start_call` (@kap-sitzung-ausgehend) mit drei Unterschieden. Erstens hält die Sitzung über `owner` den Zustand des Streams am Leben, solange er registriert ist (@kap-streams-leser). Zweitens setzt sie keine Frist: Die Zeitgrenze eines Streams gilt für jedes Warten auf ein Element, nicht für den ganzen Stream. Drittens hängt sie den Kredit an die Argumente, in denselben Puffer. Der Kommentar nennt den Grund: Beide gehen hinaus, oder keiner. Mit zwei Aufrufen von `send` könnte der zweite scheitern, etwa weil der Speicher ausgeht, nachdem der erste die Anfrage schon eingereiht hat. `start_stream` würfe dann und gäbe die Nachrichten-ID frei, während die Gegenseite den Stream schon bedient; ein späterer Aufruf mit derselben ID bekäme dessen Antwort.

Ein offener Stream zählt außerdem in `waiting_calls_` als wartender Aufruf. Die Leseschleife des Lesers pausiert also nie am Limit der Aufrufe in Bearbeitung, solange Elemente kommen können.

Nachschub gewährt `grant_credit`. `poll` ruft es jedes Mal, wenn der Leser ein Element abnimmt:

#auszug("src/session.cpp", "void session::grant_credit(", markiert: ("if (buffer.consumed < std::max<std::uint32_t>(stream_window_ / 2, 1)) {",))

Kredit geht erst hinaus, wenn `consumed` das halbe Fenster erreicht, mindestens aber ein Element. Ist der Stream schon zu Ende, weil seine Antwort da ist, geht keiner mehr hinaus: Der Schreiber sendet nichts mehr. Scheitert das Senden am Speicher, bleibt alles, wie es war, und das nächste abgenommene Element versucht es erneut.

@tab-kredit-zaehler verfolgt die Zähler beider Seiten über die Zeit, mit einem Fenster von vier Elementen und einem Generator, der endlos zählt, wie im Test „the other side produces only as many items as the reader has room for“. In jeder Zeile hat das Fenster des Lesers vier Zellen.

#figure(
  table(
    columns: (auto, 1fr, auto, auto, auto, auto, auto, auto),
    align: (center, left, center, center, center, center, center, center),
    table.header(
      [], [], table.cell(colspan: 4)[Leser], table.cell(colspan: 2)[Schreiber],
      [*Nr.*], [*Ereignis*], [*Fenster*], [*`items`*], [*`outstanding`*], [*`consumed`*], [*`credit`*], [*erzeugt*],
    ),
    [1], [`open`: Anfrage und `credit [7, 4]` gehen hinaus], fenster(0, 0, 4), [0], [4], [0], [0], [0],
    [2], [Der Schreiber liest beides; der Generator erzeugt 0 bis 3, sie gehen hinaus], fenster(0, 0, 4), [0], [4], [0], [4 → 0], [4],
    [3], [Der Generator erzeugt 4, das auf Kredit wartet], fenster(0, 0, 4), [0], [4], [0], [0], [5],
    [4], [Der Leser empfängt 0 bis 3], fenster(4, 0, 0), [4], [0], [0], [0], [5],
    [5], [`async_next` nimmt 0], fenster(3, 1, 0), [3], [0], [1], [0], [5],
    [6], [`async_next` nimmt 1; `credit [7, 2]` geht hinaus], fenster(2, 0, 2), [2], [2], [0], [0], [5],
    [7], [Der Schreiber liest den Kredit, sendet 4, erzeugt und sendet 5, erzeugt 6 und wartet], fenster(2, 0, 2), [2], [2], [0], [2 → 0], [7],
    [8], [Der Leser empfängt 4 und 5], fenster(4, 0, 0), [4], [0], [0], [0], [7],
  ),
  placement: auto,
  caption: [Die Zähler eines Streams mit Fenster 4. Im Fenster des Lesers: gefüllt die Elemente in `items`, grau `consumed`, umrandet `outstanding`. Die Summe ist in jeder Zeile 4.],
) <tab-kredit-zaehler>

Der Test prüft die Spalte „erzeugt“ nach den Zeilen 3, 5 und 7, jeweils nachdem alle Nachrichten zugestellt sind (#ort("tests/test_stream.cpp", "TEST_CASE(\"the other side produces only as many items as the reader has room for\"")).

#entscheidung(
  [Ein Fenster mit Nachschub bei halbem Fenster],
  lage: [Kredit kostet eine Nachricht. Gewährt der Leser zu oft, verdoppelt er fast die Zahl der Nachrichten; gewährt er zu selten, wartet der Schreiber.],
  optionen: [(a) Kredit für jedes abgenommene Element: eine Nachricht je Element, in beide Richtungen. (b) Kredit erst, wenn das ganze Fenster abgenommen ist: Der Schreiber steht dann jedes Mal still, bis der Kredit bei ihm ist. (c) Kredit, sobald das halbe Fenster abgenommen ist.],
  wahl: [(c), mit `max(Fenster / 2, 1)` als Schwelle. Während der Kredit unterwegs ist, hat ein Schreiber, dessen Leser mithält, noch das halbe Fenster an Kredit und arbeitet weiter, und je Fenster gehen nur zwei Kredit-Nachrichten hinaus. Wie groß das Fenster sein soll, hängt von Elementgröße und Laufzeit ab; es ist eine Option des Lesers, denn er bezahlt den Puffer. Beim Schreiber begrenzt dieselbe Option die ungeschriebenen Elemente (@kap-streams-schreibfenster). Ein Fenster von 0 gilt als 1, sonst dürfte der Schreiber nie senden; nach oben begrenzt es die Breite des Zählers in `remote.credit` auf $2^32 - 1$.],
  beleg: [#ort("src/session.cpp", "void session::grant_credit("), #ort("src/session.cpp", "stream_window_{static_cast"). Tests: „the other side produces only as many items as the reader has room for“, „a stream window of zero counts as one“. Benchmark aus Commit 1f2f828 (@kap-streams-kosten).],
)

=== Mehr Elemente als Kredit

Ein Schreiber, der sich nicht an den Kredit hält, könnte den Leser zwingen, beliebig viel zu puffern. `on_item` lässt das nicht zu:

#auszug("src/session.cpp", "void session::on_item(", markiert: ("if (buffer.outstanding == 0) {", "conn_->send({.header = pack_cancel(item->msgid), .payload = {}});"))

Elemente für eine unbekannte Nachrichten-ID oder für einen Stream, den der Leser aufgegeben hat, verwirft `on_item` stillschweigend: Sie waren schon unterwegs, als der Leser aufgab, und sind kein Fehler. Kommt dagegen ein Element, obwohl `outstanding` null ist, scheitert der Stream mit `protocol_error`. Die Sitzung trägt ihn aus wie einen aufgegebenen Aufruf: Der Eintrag in `calls_` bleibt, damit die Nachrichten-ID bis zur Antwort belegt ist, verweist aber auf keinen Stream mehr. `remote.cancel` sagt dem Schreiber, dass er aufhören soll. Die Verbindung bleibt offen; nur dieser Stream scheitert. Elemente, die vor dem Fehler kamen, bekommt der Leser noch. Der Test „items beyond the room granted fail a stream with protocol_error“ spielt einen solchen Schreiber über das rohe Ende einer In-Memory-Pipe: Bei einem Fenster von 2 sendet er drei Elemente und erwartet die Elemente 0 und 1, dann `protocol_error`, dann `remote.cancel`.

=== Ein Fenster für das Schreiben <kap-streams-schreibfenster>

Kredit schützt den Leser. Den Schreiber schützt er nicht, denn den Kredit gewährt die Gegenseite: Ein einzelnes `remote.credit` erlaubt bis zu 2#super[32] − 1 Elemente, mehrere zusammen bis 2#super[64] − 1. Gewährt ein Leser so viel und liest dann nichts, kommen die Schreibvorgänge nicht voran, aber `connection::send` reiht trotzdem jedes Element ein, ohne zu warten. Bis nach 0.4.0 lief `send_items` dann weiter, solange der Generator lieferte, und die Warteschlange wuchs ohne Grenze. Lief der Generator auf dem Strand und endete nie, gab der Stream den Strand nicht einmal ab, denn weder der Generator noch `wait_for_credit` noch das Einreihen hielt an; so kam auch kein Schreibvorgang voran (F41).

Seither hat ein Stream auch auf der Seite, die ihn bedient, ein Fenster: Höchstens `stream_window` seiner Elemente warten darauf, geschrieben zu werden, das Fenster aus den Optionen dieser Seite. Gezählt wird mit einem Token wie bei den Ablehnungen (@kap-sitzung-ablehnungen). `send_item` gibt jedem Element eine Kopie in `keep_alive` mit, und der Aufruf hält das Token nur über einen `weak_ptr`, `unwritten_items`:

#auszug("src/session.cpp", "void send_item(context *ctx, msgpack::sbuffer item) {", markiert: ("if (unwritten.use_count() == 0) {", "wake(*waiting->credit_signal);", ".keep_alive = std::move(unwritten)"))

Die Verbindung gibt eine Nachricht frei, sobald sie geschrieben ist oder verworfen wird, weil die Verbindung schließt (@kap-verbindung-senden). Die Zahl der Kopien, `use_count()`, ist also die Zahl der ungeschriebenen Elemente, und `wait_for_credit` lässt das nächste Element erst hinaus, wenn sie unter dem Fenster liegt. Ist die letzte Kopie fort, ruft `shared_ptr` den Deleter, und der weckt den Stream, falls er wartet; das nächste Element legt ein neues Token an. Nur das letzte Element weckt, wie der Kommentar in `wait_for_credit` sagt. Ein Stream, der sein Fenster gefüllt hat, wartet also, bis die Verbindung alle seine Elemente geschrieben hat, nicht nur eines. Das kostet wenig, denn was sich während eines Schreibvorgangs ansammelt, geht ohnehin zusammen hinaus (@abb-gather).

Drei Einzelheiten haben ihre Gründe:

- *Das Token besitzt nichts.* Sein Zeiger ist null, auch solange Elemente es halten; ob es lebt, sagt allein der Zähler. Deshalb fragt `send_item` nach `use_count() == 0` und nicht nach dem Zeiger. Die erste Fassung prüfte den Zeiger, legte so für jedes Element ein neues Token an und zählte immer eins. Der Test „a stream leaves no more of its items unwritten than its window“ fiel durch: 1001 erzeugte Elemente statt 5.
- *Der Deleter verweist auf den Aufruf, nicht auf seine Nachrichten-ID.* Eine Anfrage, die die ID einer laufenden wiederverwendet, wird trotzdem bedient, steht aber nicht in `incoming_` (@kap-sitzung-eingehend). Über die ID fände der Deleter dann den falschen Stream oder keinen, und der richtige wartete für immer. `incoming_call` erbt deshalb von `enable_shared_from_this`, und der Deleter hält einen `weak_ptr` auf ihn; ist der Aufruf schon zu Ende, weckt er niemanden.
- *Auf Schreibvorgänge zu warten hält die Leseschleife nicht wach.* `await_credit` zählt einen Stream nur dann in `credit_waiters_`, wenn ihm Kredit fehlt. Schreibvorgänge kommen ohne die Leseschleife voran, also darf sie am Limit pausieren, während ein Stream auf sie wartet.

Wartet ein Stream, gibt er den Strand ab. Ein endloser Generator auf dem Strand hält ihn deshalb höchstens ein Fenster lang; dann laufen die Schreibvorgänge und alles andere, was auf dem Strand wartet. Der Test „a stream leaves no more of its items unwritten than its window“ gewährt über das rohe Ende einer Pipe, die weniger als ein Element fasst, Kredit für tausend Elemente und liest nichts: Bei einem Fenster von 4 erzeugt der Generator 5 Elemente, das Fenster und eines, das wartet. Der Test „a stream whose items fill its window goes on once they are written“ liest mit einem Fenster von 1 beim Schreiber hundert Elemente; jedes wartet, bis das vorige geschrieben ist.

#entscheidung(
  [Ein Fenster auch für das Schreiben],
  lage: [Den Kredit bestimmt die Gegenseite. Liest sie nicht, was sie erlaubt hat, puffert der Schreiber, was der Generator liefert (F41).],
  optionen: [(a) Den Kredit nach oben begrenzen, etwa auf das eigene Fenster. Ob gelesen wird, sagt der Kredit aber nicht, und ein kleiner Kredit, dem niemand das Lesen folgen lässt, staut sich ebenso, nur langsamer. (b) Die ungeschriebenen Elemente zählen und vor dem nächsten warten, solange sie ein Fenster füllen. (c) Eine Grenze für die ganze Schreib-Queue.],
  wahl: [(b), mit dem `stream_window` dieser Seite als Fenster. Es misst, was Speicher kostet: Elemente, die geschrieben werden sollen und nicht können. Das Token in `keep_alive` kennt die Sitzung schon von den Ablehnungen (E61). Eine Grenze für die ganze Queue (c) bremste auch Antworten und eigene Aufrufe und unterschiede nicht, wessen Nachrichten warten. Im Benchmark, abwechselnd gemessen, blieb der Durchsatz der Streams gleich.],
  beleg: [#ort("src/session.cpp", "void send_item(context *ctx, msgpack::sbuffer item) {"), #ort("src/session.cpp", "if (call.credit > 0 && unwritten < owner->stream_window()) {"). Tests: „a stream leaves no more of its items unwritten than its window“, „a stream whose items fill its window goes on once they are written“.],
)

=== Kredit am Limit der Aufrufe

Beim Schreiber belegt ein Stream einen Platz unter den Aufrufen in Bearbeitung. Ist es der letzte, würde die Leseschleife pausieren (@kap-sitzung-gegendruck) und den Kredit nie lesen, auf den der Generator wartet: Der Stream stünde für immer. Darum zählt `await_credit` die Streams, die auf Kredit warten, in `credit_waiters_`, und `must_pause_reading` pausiert nur, wenn keiner wartet (#ort("src/session.cpp", "bool session::must_pause_reading() const noexcept {")). Ein Stream, der nur auf das Schreiben seiner Elemente wartet, zählt nicht mit (@kap-streams-schreibfenster). `wake_reader` weckt eine Leseschleife, die schon pausiert. Anfragen, die in dieser Zeit ankommen, finden keinen Platz und werden mit `overloaded` abgelehnt, Benachrichtigungen verworfen, wie solange die Seite auf eigene Antworten wartet. Die Benachrichtigungen `remote.credit`, `remote.item` und `remote.cancel` verarbeitet die Sitzung auch am Limit, denn sie belegen keinen Platz (#ort("src/session.cpp", "// The notifications of remote's own are handled even at the limit")).

Der Test „streams go on while the other side is at its limit of calls“ lässt den Server mit `max_in_flight = 1` einen Stream mit Fenster 1 bedienen: Der Stream ist der einzige Aufruf, den der Server bearbeitet, und jedes der fünf Elemente braucht einen eigenen Kredit.

#vorsicht[Das Weiterlesen hat eine Kehrseite. Solange ein Stream auf Kredit wartet, pausiert der Leser auch am Limit nicht, und `refuse` lehnt jede weitere Anfrage ab (#ort("src/session.cpp", "void session::refuse(std::uint32_t msgid) {")). Die Ablehnungen liegen in der Schreib-Queue der Verbindung und belegen keinen Platz. In 0.4.0 konnte eine Gegenseite, die nie Kredit gewährt, weiter Anfragen schickt und selbst nichts liest, sie deshalb ohne Grenze auflaufen lassen (F34). Seither schließt die Sitzung die Verbindung, bevor mehr als `max_queued_refusals` ungeschrieben warten (@kap-sitzung-ablehnungen). Den umgekehrten Fall, mehr Kredit, als die Gegenseite liest, begrenzt seither das Fenster für das Schreiben (F41, @kap-streams-schreibfenster).]

== Die lesende Seite <kap-streams-leser>

Ein Stream beginnt mit `client::open` (#ort("include/remote/client.h", "stream<T> client::open(invocation<stream<T>> call) {")). `open` baut dieselbe `call_request` wie `async_call`, mit dem Unterschied, dass ein Stream nie erneut gesendet wird, und gibt sie an `stream_state::open`. `peer::open` tut dasselbe mit dem schwachen Verweis des Peers als Ziel (@kap-peer-lebensdauer). `stream_state::open` legt den Zustand an und startet den Stream auf dem Strand, sofort, wenn der aufrufende Thread den Strand schon ausführt (#ort("src/stream.cpp", "std::shared_ptr<stream_state> stream_state::open(")). Ein Handler, der einen Stream öffnet und danach etwas sendet, schickt die Anfrage also zuerst, wie bei `async_call`. `open` selbst wartet auf nichts und meldet keine Fehler; die meldet das erste `async_next` (Test „streams opened without a connection fail at their first item“).

#auszug("src/stream.cpp", "void stream_state::begin(", markiert: ("std::exchange(request_.target, {})", "s->start_stream(call_, self,"))

`begin` nimmt das Ziel aus der Anfrage heraus, bevor es die Sitzung bestimmt. Der Kommentar nennt den Grund, @abb-stream-besitz zeigt ihn: Solange der Stream registriert ist, hält die Sitzung ihn über `owner`, und ein Client hält seine Sitzung. Hielte der Stream noch das Ziel, also den Client, hielten sich Stream, Client und Sitzung gegenseitig am Leben. Die Zeitgrenze ist die der Invocation oder sonst `call_timeout` der Optionen der Sitzung. `start_stream` registriert den Zustand mit `self` als Besitzer, und der Stream merkt sich die Sitzung nur schwach, wie ein Peer.

#figure(
  diagram(
    spacing: (12mm, 11mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0), align(center)[*`stream<T>`* \ #klein[Griff des Nutzers]], name: <st>, fill: hell(farbe.nutzer), width: 34mm),
    node((2, 0), align(center)[*`next_state`* \ #klein[ein wartendes `async_next`]], name: <ns>, fill: hell(farbe.stream), width: 34mm),
    node((1, 1), align(center)[*`stream_state`* \ #klein[`pending_call`, `stream_buffer`]], name: <ss>, fill: hell(farbe.stream), width: 38mm),
    node((1, 2.2), align(center)[*`session`* \ #klein[`calls_[msgid].owner`]], name: <se>, fill: hell(farbe.sitzung), width: 38mm),
    node((3, 1), align(center)[*`client_impl`*], name: <ci>, fill: hell(farbe.client), width: 30mm),
    edge(<st>, <ss>, "-|>"),
    edge(<ns>, <ss>, "-|>"),
    edge(<se>, <ss>, "-|>", bend: 28deg, klein[solange \ registriert]),
    edge(<ss>, <se>, "--|>", bend: 28deg, klein[`weak_ptr`]),
    edge(<ci>, <se>, "-|>"),
    edge(<ss>, <ci>, "--", stroke: (paint: farbe.fehler, dash: "dashed", thickness: 0.8pt), klein[Ziel: von `begin` abgegeben], label-side: left),
  ),
  placement: auto,
  caption: [Wem ein Stream gehört, den diese Seite liest. Durchgezogen: `shared_ptr`, gestrichelt: `weak_ptr`. Den Verweis auf den Client (rot) gibt `begin` ab; sonst entstünde ein Zyklus.],
) <abb-stream-besitz>

Daraus folgt auch, dass ein Stream seinen Client überleben kann. Zerstört der Nutzer den Client, schließt dessen Destruktor die Verbindung; die Sitzung lässt alle wartenden Aufrufe und Streams mit `operation_aborted` scheitern und gibt sie dabei frei. Der Stream behält, was er gepuffert hat: Der Leser nimmt die angekommenen Elemente noch ab, dann scheitert `async_next` (Test „streams outlive their client“). Endet die Verbindung aus anderem Grund, scheitert der Stream mit dem Grund, den die Sitzung meldet (@kap-sitzung-ende; Test „streams fail when their connection closes“).

Ankommende Elemente legt `on_item` in `items` (@kap-streams-kredit). Ein Element behält den Griff seiner Nachricht, das `msgpack::object_handle`; sein Wert verweist in deren Speicher und wird erst beim Umwandeln in ein `T` kopiert (@kap-verbindung-referenzen).

=== `async_next`

`async_next` ist wie `async_call` eine mit `async_compose` zusammengesetzte Operation aus den Schritten von `strand_op.h` (@kap-client-op, @kap-client-strandop). Ihr erster Schritt, `next_op::start`, läuft beim Anstoßen (@kap-grundlagen-compose) auf dem Thread, der `async_next` aufruft, mit `co_await` also beim Warten, und nicht erst auf dem Executor des Completion Handlers. Er legt den Zustand `next_state` mit dem Allocator des Handlers an, richtet den Abbruch ein und gibt mit `start_on_strand` an den Strand ab; `dispatch` führt den nächsten Schritt sofort aus, wenn der Thread den Strand schon ausführt. Auf dem Strand beginnt die Operation und wartet, wenn nötig, auf den Timer des Streams. Danach geht sie über `return_step` auf den Executor des Handlers, und erst dort läuft `finish`. Wartet eine Coroutine mit `co_await numbers.async_next()`, fallen der Thread des Aufrufers und der Executor des Handlers zusammen; ruft ein beliebiger Thread `async_next` mit einem Callback oder mit `use_future` auf, nicht.

#auszug("include/remote/detail/stream_state.h", "    void start(Self &self) {", davor: 1, markiert: ("enable_total_cancellation()",))

Auf dem Strand beginnt die Operation mit `next_state::begin` (#ort("src/stream.cpp", "bool next_state::begin() noexcept {")). Wartet schon ein anderes `async_next`, scheitert das neue mit `already_started` (Test „only one async_next may wait on a stream at a time“), denn ein Stream hat nur einen Timer, auf dem gewartet wird. Sonst sieht `begin` mit `poll` nach, ob etwas da ist, und stellt nur, wenn nicht, den Timer auf die Frist dieses Wartens:

#auszug("src/stream.cpp", "bool stream_state::poll(", markiert: ("s->grant_credit(call_);",))

`poll` gibt zuerst Elemente heraus und erst, wenn keine mehr da sind, das Ende mit seinem Fehler. Elemente, die vor einem Fehler kamen, erreichen den Leser deshalb immer. Jedes abgenommene Element zählt in `consumed` und kann Kredit auslösen. Das Ende liefert `poll` immer wieder, ein beendeter Stream sagt es bei jedem weiteren `async_next` (Test „streams that have ended keep saying so“).

Endet das Warten, sieht `end_wait` nach, warum:

#auszug("src/stream.cpp", "bool next_state::end_wait(", markiert: ("if (stream.poll(next_)) {", "stream.time_out();"))

Drei Gründe sind möglich:

- *Ein Element oder das Ende kam.* `on_item` und das Ende des Streams brechen das Warten auf dem Timer ab. `poll` steht zuerst und gewinnt auch gegen einen Abbruch, der gleichzeitig kam: Ist ein Element da, nimmt die Operation es.
- *Die Operation wurde abgebrochen.* Sie scheitert mit `operation_aborted`, nimmt kein Element, und der Stream geht weiter, als wäre sie nie gestartet (Test „a cancelled async_next leaves its stream as it was“). Deshalb unterstützt `async_next` neben dem terminalen und dem partiellen auch den totalen Abbruch, der verspricht, dass die Operation keine Wirkung hatte (@kap-grundlagen-abbruch). `async_call` kann das nicht versprechen, denn die Gegenseite hat den Handler vielleicht schon ausgeführt.
- *Die Zeitgrenze lief ab.* `time_out` gibt den Stream auf wie einen Aufruf, der zu lange braucht: Er sendet `remote.cancel` und beendet den Stream mit `timed_out`, das auch jedes weitere `async_next` meldet. Die Zeitgrenze gilt für jedes Warten auf ein Element einzeln, denn `start_wait` stellt den Timer bei jedem Warten neu (Tests „async_next fails with timed_out if no item comes in time“, „the timeout applies to each wait for an item, not to the whole stream“).

Zurück auf dem Executor des Handlers läuft `finish`:

#auszug("include/remote/detail/stream_state.h", "    void finish(Self &self) {", davor: 1, markiert: ("state_.reset();", "convert_value<T>"))

Stehen noch Abbrüche aus, die an den Strand weitergeleitet wurden, geht die Operation erst noch einmal dorthin zurück, denn sie verweisen auf den Zustand (@kap-client-strandop). Dann gibt `finish` den Zustand frei, bevor es den Handler ruft, damit der Speicher aus dem Allocator des Handlers wieder frei ist, und wandelt das Element in ein `T`. Scheitert das, endet nur dieses `async_next` mit `invalid_result`; der Stream geht weiter.

=== Aufgeben

`close`, der Destruktor von `stream` und die Zuweisung eines anderen Streams rufen `stream_state::close`, das `abandon` auf den Strand bringt (#ort("src/stream.cpp", "void stream_state::close(")):

#auszug("src/stream.cpp", "void stream_state::abandon() noexcept {")

Ist der Stream noch nicht zu Ende, trägt `abandon_call` ihn aus und sendet `remote.cancel`; die Nachrichten-ID bleibt belegt, bis die Antwort kommt (@kap-sitzung-abbruch). Ein `async_next`, das gerade wartet, endet mit `operation_aborted` (Test „closing a stream ends the async_next that waits on it“). Die Elemente, die niemand mehr abnimmt, werden verworfen. Auf der Gegenseite zerstört der Abbruch den Generator an seinem `co_yield`, und die Verbindung bleibt benutzbar (Test „giving up on a stream destroys its generator on the other side“ mit den drei Fällen Schließen, Zerstören und Zuweisen). Wie Asios I/O-Objekte muss ein Stream vor dem Execution Context seiner Verbindung zerstört werden.

#vorsicht[`next()` wartet mit `use_future` auf `async_next`. Der Executor der Verbindung muss dafür auf einem anderen Thread laufen; ruft ein Thread, der ihn ausführt, `next()` auf, verklemmt er sich, wie bei `call` (Test „next() blocks until the next item comes“).]

@tab-stream-enden fasst zusammen, wie ein Stream enden kann und was beide Seiten dabei sehen.

#figure(
  table(
    columns: (auto, 1fr, 1fr),
    table.header[Anlass][Leser][Schreiber],
    [Körper endet], [übrige Elemente, dann `nullopt`], [sendet `[1, msgid, nil, nil]`],
    [Körper oder Handler wirft], [übrige Elemente, dann `procedure_failed`], [Fehlerantwort],
    [Prozedur unbekannt, Argumente falsch], [erstes `async_next`: `unknown_procedure` oder `invalid_arguments`], [Fehlerantwort, ohne den Handler],
    [keine Verbindung], [erstes `async_next`: `not_connected`], [–],
    [`close`, Zerstören, Zuweisen], [wartendes `async_next`: `operation_aborted`; Elemente verworfen], [`remote.cancel`: Generator zerstört, Antwort],
    [Zeitgrenze abgelaufen], [`timed_out`, auch bei jedem weiteren `async_next`], [`remote.cancel`: Generator zerstört, Antwort],
    [`async_next` abgebrochen], [dieses `async_next`: `operation_aborted`; der Stream geht weiter], [merkt nichts],
    [Element ohne Kredit], [Elemente davor, dann `protocol_error`], [`remote.cancel`],
    [Verbindung endet], [Elemente davor, dann der Fehler der Verbindung], [Aufruf abgebrochen: Generator zerstört],
  ),
  caption: [Wie ein Stream endet.],
) <tab-stream-enden>

== Was ein Stream kostet <kap-streams-kosten>

Der Benchmark `bench_calls` (@kap-werkzeuge-benchmark) liest in drei Szenarien die Elemente eines Streams von `count` über Loopback-TCP, mit Fenstern von 1, 16 und 256 Elementen (#ort("bench/bench_calls.cpp", "\"stream, window 1\"")). Commit 1f2f828 nennt die Ergebnisse: Mit Fenster 1 schafft ein Stream etwa 22 000 Elemente je Sekunde, mit 16 oder 256 zwischen 60 000 und 75 000.

Mit Fenster 1 wartet jedes Element auf seinen Kredit: Der Leser nimmt ab, gewährt eines, und erst dann sendet der Schreiber das nächste, ein Umlauf je Element. Ab 16 gewährt der Leser in Paketen von acht, und beide Seiten arbeiten gleichzeitig. Dass 256 kaum mehr bringt als 16, spricht dafür, dass dann nicht mehr der Kredit begrenzt, sondern die Arbeit je Element: serialisieren, senden, zerlegen, umwandeln.

Im Speicher kostet ein Stream beim Leser seinen `stream_state` mit Timer und höchstens ein Fenster an Elementen, jedes mit dem Speicher seiner Nachricht. Beim Schreiber kosten die Rahmen von `serve_request`, `invoke_stream`, `send_items` und dem Generator, ein vorab erzeugtes Element, der Timer für das Warten auf Kredit, sobald er gebraucht wird, und höchstens das eigene Fenster an Elementen in der Warteschlange der Verbindung, gleich wie viel Kredit der Leser gewährt; bis nach 0.4.0 begrenzte sie nur der Kredit (F41). So begrenzt jede Seite mit ihrem eigenen Fenster, was sie puffert.

#merke[Ein Stream ist ein Aufruf, dessen Antwort ihn beendet; dazwischen fließen Elemente als Benachrichtigungen. Der Leser bestimmt das Tempo mit Kredit: höchstens ein Fenster im Puffer, Nachschub bei halbem Fenster. Der Schreiber zieht die Elemente aus einem synchronen Generator, immer eines vor dem Kredit, lässt höchstens sein eigenes Fenster ungeschrieben und zerstört den Generator, wenn der Leser aufgibt.]

#fragen(
  [Woran erkennt der Compiler eine Stream-Prozedur, und welche Fehler weist er ab, bevor etwas läuft?],
  [Warum hält ein `generator` am Anfang und am Ende an, und was ginge schief, wenn er am Ende nicht anhielte?],
  [Warum kann der Körper eines Generators kein `co_await` enthalten, und was tut ein Handler, der vor dem ersten Element warten muss?],
  [Warum darf ein Generator auf die Argumente seines Aufrufs verweisen, und wann geht das schief?],
  [Mit Fenster 4 erzeugt ein endloser Generator zunächst 5 Elemente, nach dem ersten abgenommenen Element immer noch 5, nach dem zweiten 7. Woher kommt jede dieser Zahlen?],
  [Warum regelt `remote` das Tempo eines Streams mit Kredit statt mit dem Gegendruck von TCP?],
  [Warum gehen Anfrage und erster Kredit im selben Puffer hinaus, und was passiert, wenn ein Schreiber mehr Elemente sendet, als er Kredit hat?],
  [Warum wartet ein Stream auch auf das Schreiben seiner Elemente, obwohl der Leser ihm Kredit gewährt hat, und warum weckt ihn erst das letzte geschriebene Element?],
  [Was unterscheidet ein abgebrochenes `async_next` von einem, dessen Zeitgrenze abläuft, und warum unterstützt `async_next` den totalen Abbruch, `async_call` aber nicht?],
)

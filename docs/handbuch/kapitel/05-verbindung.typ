#import "../../vorlage.typ": *

= Die Verbindung <kap-verbindung>

`detail::connection` macht aus einem TCP-Socket einen Strom von msgpack-Nachrichten. Client und Server benutzen dieselbe Klasse. Sie hat drei Aufgaben: Nachrichten aus dem Bytestrom lösen, dabei Grenzen durchsetzen, und ausgehende Nachrichten so schreiben, dass sie sich nicht vermischen. Dieses Kapitel ist das algorithmisch dichteste des Handbuchs.

== Schnittstelle

#auszug("include/remote/detail/connection.h", "/// A TCP stream of msgpack messages.", bis: "};")

Die Klasse ist absichtlich *nicht threadsicher*. Alle Methoden müssen auf dem Executor des Sockets laufen, und der ist immer ein Strand: beim Client der Strand von `client_impl`, beim Server der Strand, den die Verbindung bei der Annahme bekam. Weil auf einem Strand nie zwei Dinge gleichzeitig laufen, braucht `connection` keine Locks, weder für den Unpacker noch für die Schreib-Queue.

Pro Verbindung gibt es genau einen Leser, die Leseschleife des Clients oder des Servers. `receive()` wird also nie zweimal gleichzeitig aufgerufen. Schreiben dagegen darf jeder, der auf dem Strand läuft, beliebig oft: `send()` stellt nur in die Queue.

== Der Konstruktor

#auszug("src/connection.cpp", "connection::connection(boost::asio::ip::tcp::socket socket, const options &opts)")

Zwei Dinge passieren hier. Der Unpacker bekommt eine Referenzfunktion und Grenzen (@kap-verbindung-referenzen, @kap-verbindung-grenzen). Und der Socket bekommt `TCP_NODELAY`.

#entscheidung(
  [`TCP_NODELAY` setzen],
  lage: [RPC-Nachrichten sind klein und warten aufeinander: Der Client schickt eine Anfrage und wartet auf die Antwort.],
  optionen: [(a) Voreinstellung lassen. Dann hält Nagles Algorithmus kleine Segmente zurück, bis das vorige bestätigt ist, und zusammen mit verzögerten ACKs des Empfängers kostet das bis zu einige zehn Millisekunden je Austausch. (b) `TCP_NODELAY` setzen.],
  wahl: [(b). Scheitert das Setzen, ist das kein Fehler: Es passiert nur, wenn die Gegenstelle schon weg ist, und das meldet das erste Lesen ohnehin.],
  beleg: [#ort("src/connection.cpp", "socket_.set_option(boost::asio::ip::tcp::no_delay{true}, ignored);")],
)

== Nachrichten lesen: `receive()` <kap-verbindung-receive>

#auszug("src/connection.cpp", "boost::asio::awaitable<msgpack::object_handle> connection::receive() {", markiert: ("complete = unpacker_.next(message);", "if (message_size_ + pending > max_message_size_) {", "co_await socket_.async_read_some("))

=== Die Idee: erst zerlegen, dann lesen

#figure(
  diagram(
    spacing: (10mm, 7mm),
    node-stroke: 0.7pt,
    node-inset: 6pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0), [Start], shape: fletcher.shapes.pill, name: <s>),
    node((0, 1), align(center)[`next()` \ #klein[aus dem Puffer zerlegen]], name: <n>, fill: hell(farbe.protokoll), width: 38mm),
    node((0, 2), align(center)[verbrauchte Bytes zählen \ #klein[`message_size_ += vorher − nachher`]], name: <z>, width: 38mm),
    node((0, 3), align(center)[Grenze überschritten?], shape: fletcher.shapes.diamond, name: <g>, fill: hell(farbe.fehler)),
    node((0, 4.2), align(center)[vollständig?], shape: fletcher.shapes.diamond, name: <v>),
    node((-1.4, 4.2), align(center)[Nachricht \ zurückgeben], name: <ret>, fill: hell(farbe.server), shape: fletcher.shapes.pill),
    node((1.6, 4.2), align(center)[mind. 64 KiB reservieren, \ `async_read_some` \ direkt in den Puffer], name: <r>, fill: hell(farbe.transport), width: 40mm),
    node((1.6, 3), align(center)[`message_too_large` \ werfen], name: <t>, fill: hell(farbe.fehler)),
    node((-1.4, 1), align(center)[Fehler im Format \ → `protocol_error`], name: <pe>, fill: hell(farbe.fehler)),
    edge(<s>, <n>, "-|>"),
    edge(<n>, <z>, "-|>"),
    edge(<n>, <pe>, "-|>", klein[wirft]),
    edge(<z>, <g>, "-|>"),
    edge(<g>, <t>, "-|>", klein[ja]),
    edge(<g>, <v>, "-|>", klein[nein]),
    edge(<v>, <ret>, "-|>", klein[ja]),
    edge(<v>, <r>, "-|>", klein[nein]),
    edge(<r>, <n>, "-|>", bend: -40deg, klein[neue Bytes]),
  ),
  caption: [Der Ablauf von `receive()`. Gelesen wird erst, wenn der Puffer keine vollständige Nachricht mehr enthält.],
) <abb-receive>

Die Reihenfolge ist wichtig. Ein einziges `async_read_some` kann mehrere Nachrichten auf einmal liefern, etwa wenn ein Client im Pipelining viele Anfragen schickt. Was übrig bleibt, liegt im Puffer des Unpackers. Der nächste Aufruf von `receive()` findet die nächste Nachricht dann schon beim ersten `next()`, ohne den Socket anzufassen. Würde `receive()` zuerst lesen, wartete es auf neue Bytes, obwohl eine fertige Nachricht im Puffer liegt, und im schlimmsten Fall für immer.

=== Inkrementelles Zerlegen

`msgpack::unpacker::next()` ist inkrementell. Ist die Nachricht unvollständig, gibt es `false` zurück, *merkt sich aber, wie weit es gekommen ist*: wie tief es verschachtelt ist, welche Arrays schon angelegt sind, wie viele Elemente noch fehlen. Die Bytes, die es verarbeitet hat, gelten als verbraucht, und `nonparsed_size()` wird kleiner. Beim nächsten Aufruf setzt es an derselben Stelle fort. Deshalb ist der Unpacker ein Mitglied der Verbindung und keine lokale Variable: Sein Zustand muss die einzelnen Aufrufe von `receive()` überdauern.

=== Fehler übersetzen

`next()` wirft zwei Arten von Ausnahmen. `msgpack::size_overflow` kommt, wenn eine der Grenzen aus `limits_for()` verletzt ist. Alles andere ist ein `msgpack::unpack_error`, also ein kaputtes Format. `receive()` übersetzt beides in `system_error` mit einem Code von `remote`, sodass die Aufrufer nur eine Art von Ausnahme sehen.

#vorsicht[`size_overflow` erbt von `unpack_error`. Stünden die beiden `catch` in umgekehrter Reihenfolge, würde jede verletzte Grenze als `protocol_error` gemeldet. Clang warnt in diesem Fall, weil der zweite Handler nie erreicht würde.]

=== Die Größe zählen

msgpack selbst kennt keine Grenze für die Größe einer ganzen Nachricht. `receive()` zählt deshalb selbst mit, in zwei Teilen:

- *`message_size_`* summiert die Bytes, die der Unpacker für die aktuelle Nachricht verbraucht hat: die Differenz von `nonparsed_size()` vor und nach `next()`, über alle Durchläufe der Schleife.
- *`pending`* gleicht eine Eigenheit des Unpackers aus. Bei einem `str`, `bin` oder `ext` verbraucht er zunächst nur den Kopf und wartet, bis die *ganze* Nutzlast im Puffer liegt. Solange sie unvollständig ist, tauchen die schon gepufferten Bytes nicht in der Differenz auf. Ohne `pending` könnte ein Gegenüber einen String von 60 MiB stückweise schicken, und `message_size_` bliebe bei wenigen Bytes.

Ist die Nachricht vollständig, ist `pending` null: Die restlichen Bytes im Puffer gehören dann schon zur nächsten Nachricht. Die Prüfung steht *vor* dem nächsten Lesen. Eine Verbindung puffert also höchstens `max_message_size` plus einen Lesevorgang, bevor sie abbricht.

`message_size_` ist aus demselben Grund ein Mitglied wie der Unpacker: Der Zähler gehört zum Zustand des Zerlegens. Würde ein `receive()` mitten in einer Nachricht abgebrochen und erneut aufgerufen, stimmten Unpacker und Zähler weiter überein.

=== Ein Beispiel

Angenommen, die Anfrage `[0, 7, "echo", ["<100 KiB>"]]` kommt in zwei Lesevorgängen an, und `max_message_size` ist die Voreinstellung:

#figure(
  table(
    columns: (auto, auto, auto, auto, auto, 1fr),
    table.header[Runde][im Puffer][`next()`][verbraucht][`pending`][Folge],
    [1], [0 B], [false], [0], [0], [lesen: 64 KiB kommen],
    [2], [64 KiB], [false], [15 B: Array-Kopf, 0, 7, `"echo"`, Kopf der Parameter, Kopf des Strings], [≈ 64 KiB], [Grenze eingehalten, lesen],
    [3], [≈ 100 KiB], [*true*], [≈ 100 KiB], [0], [`message_size_ = 0`, zurückgeben],
  ),
  caption: [`receive()` bei einer Nachricht, die über zwei Lesevorgänge verteilt ankommt.],
)

Der Test „servers close connections that stream an oversized value“ prüft genau den Fall, den `pending` abdeckt: Er schickt den Kopf eines Strings von 1 MiB und dann 8 KiB Nutzlast an einen Server mit `max_message_size = 1024`.

=== Mehr Bytes lesen

`reserve_buffer(read_size)` sorgt für mindestens 64 KiB freien Platz. Dazu schiebt der Unpacker unverbrauchte Bytes an den Anfang seines Puffers oder legt einen neuen, größeren Puffer an. Der Socket liest *direkt in den Puffer des Unpackers*, ohne Zwischenkopie. `buffer_capacity()` kann größer als 64 KiB sein, dann wird auch mehr gelesen. `buffer_consumed(n)` teilt dem Unpacker mit, wie viele neue Bytes gültig sind.

`co_await … deferred` hält die Coroutine an, bis Daten da sind. Transportfehler kommen als `system_error` heraus: `eof`, wenn die Gegenstelle schließt, `connection_reset`, `operation_aborted`, wenn `close()` die Verbindung beendet.

== Grenzen <kap-verbindung-grenzen>

=== Warum die Größe allein nicht reicht

Die erste Fassung von `remote` hatte nur `max_message_size`. Das schützt den Lesepuffer, aber nicht den Speicher. msgpack legt den Speicher für die Elemente eines Arrays oder einer Map an, *sobald es den Kopf liest*, bevor ein einziges Element angekommen ist. Die fünf Bytes `dd ff ff ff ff` sind der Kopf eines Arrays mit 4.294.967.295 Elementen. Bei 24 Bytes je `msgpack::object` fordert der Unpacker dafür rund 96 GiB an. Unter macOS gelang diese Anforderung sogar (der Speicher wird erst bei Benutzung belegt), und die Verbindung wartete einfach auf die Elemente.

Eine Grenze für die Elementzahl, abgeleitet aus der Nachrichtengröße, reicht auch nicht. Köpfe lassen sich verschachteln: Jedes Element eines Arrays kann wieder der Kopf eines Arrays sein, und jede Ebene fordert erneut an.

#figure(
  cetz.canvas(length: 1cm, {
    import cetz.draw: *
    let ebenen = 4
    for i in range(ebenen) {
      let y = -i * 0.85
      rect((0, y - 0.3), (1.6, y + 0.3), fill: hell(farbe.fehler), stroke: 0.6pt + farbe.fehler, radius: 0.05)
      content((0.8, y), text(size: 8pt, font: schrift-code)[dc 00 10])
      content((1.8, y), anchor: "west", text(size: 8pt)[Ebene #(i + 1): 3 Bytes auf der Leitung])
      let w = 2.6 + i * 1.1
      rect((6.2, y - 0.3), (6.2 + w, y + 0.3), fill: hell(farbe.transport), stroke: 0.6pt + farbe.transport, radius: 0.05)
      content((6.3 + w, y), anchor: "west", text(size: 8pt)[+ `n` × 24 Bytes])
    }
    content((0.8, 0.65), text(size: 8pt, weight: "bold")[gesendet])
    content((7.4, 0.65), text(size: 8pt, weight: "bold")[angefordert])
  }),
  caption: [Jede Ebene kostet auf der Leitung nur ihren Kopf, fordert aber Speicher für alle angekündigten Elemente an. Die Anforderung wächst mit Tiefe × Elementzahl, nicht mit der Größe der Nachricht.],
) <abb-verschachtelung>

=== Die Grenzen im Code

#auszug("src/connection.cpp", "// msgpack allocates storage for the elements of an array or map when it reads the header,", bis: "            /*depth=*/max_depth};", davor: 0)

#figure(
  table(
    columns: (auto, auto, 1fr),
    table.header[Grenze][Wert][Begründung],
    [Elemente je Array], [`min(max_elements, max_message_size)`], [Jedes Element braucht mindestens ein Byte. Mehr Elemente als Bytes kann eine Nachricht, die passt, nicht haben.],
    [Paare je Map], [`min(max_elements, max_message_size / 2)`], [Jedes Paar braucht mindestens zwei Bytes.],
    [`str`, `bin`, `ext`], [`max_message_size`], [Siehe den Kasten unten.],
    [Tiefe], [32], [Fest. Die Nachricht selbst und das Array der Parameter belegen zwei Ebenen, 30 bleiben für Argumente und Ergebnisse.],
    [Untergrenze für `max_elements`], [4], [Eine Anfrage ist ein Array aus vier Elementen. Ein kleinerer Wert würde jede Nachricht ablehnen.],
  ),
  caption: [Die Grenzen, die `limits_for` dem Unpacker gibt.],
)

Im schlimmsten Fall kann eine Nachricht damit etwa $32 times 1.048.576 times 48$ Bytes anfordern, rund 1,5 GiB (48 Bytes ist die Größe eines Map-Paars). Der größte Teil davon ist Adressraum, der nie berührt wird: Tatsächlich belegt wird Speicher erst, wenn Elemente ankommen, höchstens etwa 24 Bytes je empfangenem Byte, weil jedes Element von mindestens einem Byte ein Objekt von 24 Bytes erzeugt. Wer nicht vertrauenswürdige Gegenstellen bedient, setzt `max_elements` und `max_message_size` auf das, was seine Prozeduren brauchen.

#vorsicht[Die Grenzen für `str`, `bin` und `ext` prüft msgpack nur bei Werten, die es in die Zone *kopiert* (@kap-verbindung-referenzen). Werte, die auf den Lesepuffer verweisen, prüft es nicht, und auch kopierte Werte erst, wenn ihre Nutzlast vollständig da ist. Ein String-Kopf, der 4 GiB ankündigt, scheitert also nicht am Kopf. Er scheitert an der Zählung in `receive()`, sobald `message_size_ + pending` die Grenze übersteigt. Die eigentliche Schranke für Strings und Binärdaten ist diese Zählung.]

=== Was der Aufrufer sieht

- *Eine Antwort ist auf dem Client zu groß:* Die Leseschleife endet mit `message_too_large`, und alle Aufrufe, die auf der Verbindung warten, schlagen mit `message_too_large` fehl.
- *Eine Anfrage ist auf dem Server zu groß:* Der Server kann niemandem einen Fehler melden, denn er hat die msgid nicht. Er schließt die Verbindung. Die Aufrufe des Clients scheitern mit einem Transportfehler wie `eof`, wie bei jeder geschlossenen Verbindung.

#entscheidung(
  [Grenzen für Elemente und Tiefe],
  lage: [Wenige Bytes konnten den Unpacker Gigabytes anfordern lassen. `max_message_size` allein begrenzt die Anforderung nicht.],
  optionen: [(a) Eigenen Parser schreiben, der erst bei Ankunft anfordert. Viel Code, und die Umwandlung `as<T>()` braucht trotzdem msgpack-Objekte. (b) Die `unpack_limit` von msgpack nutzen: Sie prüft beim Lesen des Kopfes, vor der Anforderung.],
  wahl: [(b), mit einer neuen Option `max_elements` und fester Tiefe 32. Ein `size_overflow` wird zu `message_too_large`.],
  beleg: [#ort("src/connection.cpp", "msgpack::unpack_limit limits_for(const options &opts) {"). Tests: „servers close connections that announce more elements than max_elements“, „… nested deeper than the depth limit“, „max_elements below the size of a message is treated as 4“, „clients reject responses with more elements than max_elements“.],
)

Der Test für die Tiefe enthält eine Lehre, die für alle Tests gilt. Seine erste Fassung schickte `[[[…nil]]]`, hundert Ebenen tief, und bestand auch ohne Grenze für die Tiefe: Das Objekt ist gültiges msgpack, aber kein msgpack-rpc, also schloss `parse_message` die Verbindung ohnehin. Die heutige Fassung verpackt die Verschachtelung in eine gültige Anfrage. Ohne Grenze antwortet der Server darauf mit `unknown_procedure`, mit Grenze schließt er die Verbindung. *Ein Test beweist erst etwas, wenn man ihn ohne die Korrektur hat scheitern sehen.*

== Referenzen in den Lesepuffer <kap-verbindung-referenzen>

Wenn msgpack einen String, Binärdaten oder einen `ext`-Wert zerlegt, fragt es eine Referenzfunktion: Soll der Wert auf die Bytes im Lesepuffer zeigen, oder soll er in die Zone kopiert werden?

#auszug("src/connection.cpp", "// Decides, for each str, bin and ext value,", bis: "    return size >= read_size;", davor: 0)

Zeigt ein Wert in den Puffer, muss der Puffer so lange leben wie die Nachricht. msgpack zählt dafür Referenzen auf jeden Puffer. Liegt ein Verweis vor, schreibt der Unpacker den Puffer nicht wieder von vorn voll, sondern legt für die nächsten Bytes einen neuen an, und die Zone der Nachricht gibt den alten erst frei, wenn sie selbst stirbt.

#figure(
  cetz.canvas(length: 1cm, {
    import cetz.draw: *
    // Buffer 1, pinned by a large value.
    rect((0, 0), (6.4, 0.7), fill: hell(farbe.transport), stroke: 0.6pt + farbe.transport, radius: 0.05)
    content((0.1, 0.95), anchor: "west", text(size: 8pt)[Lesepuffer 1 (Referenzzähler 2)])
    rect((0.2, 0.1), (1.0, 0.6), fill: white, stroke: 0.4pt)
    content((0.6, 0.35), text(size: 7pt)[Anfrage A])
    rect((1.1, 0.1), (5.6, 0.6), fill: hell(farbe.api), stroke: 0.4pt)
    content((3.35, 0.35), text(size: 7pt)[Anfrage B: String von 80 KiB])
    // Buffer 2.
    rect((7.0, 0), (10.6, 0.7), fill: hell(farbe.transport), stroke: 0.6pt + farbe.transport, radius: 0.05)
    content((7.1, 0.95), anchor: "west", text(size: 8pt)[Lesepuffer 2 (aktuell)])
    // Zones.
    rect((0.2, -1.6), (2.2, -0.8), fill: hell(farbe.protokoll), stroke: 0.6pt + farbe.protokoll, radius: 0.05)
    content((1.2, -1.2), text(size: 7.5pt)[Zone A \ Kopie von `"put"`, `"x"`])
    rect((3.0, -1.6), (5.6, -0.8), fill: hell(farbe.protokoll), stroke: 0.6pt + farbe.protokoll, radius: 0.05)
    content((4.3, -1.2), text(size: 7.5pt)[Zone B \ Objekte, Verweis])
    line((4.3, -0.8), (3.35, 0.1), mark: (end: ">", fill: black), stroke: 0.6pt)
    content((4.6, -0.45), anchor: "west", text(size: 7pt)[zeigt in den Puffer, hält ihn])
    content((1.2, -1.95), text(size: 7pt)[hält keinen Puffer])
  }),
  caption: [Kleine Werte werden in die Zone kopiert, Anfrage A hält deshalb keinen Puffer fest. Der große String von Anfrage B zeigt in den Puffer und hält ihn am Leben, bis B bearbeitet ist.],
) <abb-referenzen>

#entscheidung(
  [Nur große Werte verweisen in den Lesepuffer],
  lage: [Bis Version 0.2.0 verwies jeder String in den Puffer. Ein Server hält jede laufende Anfrage am Leben, bis ihr Handler fertig ist, und es gibt keinen Gegendruck. Eine Anfrage von wenigen Bytes mit einem kurzen String hielt so einen ganzen Puffer von 64 KiB fest; tausend langsame Anfragen hielten 64 MiB.],
  optionen: [(a) Alles kopieren. Einfach, und die msgpack-Grenzen greifen wieder, aber große Werte liegen dann zweimal im Speicher, im Puffer und in der Zone. (b) Alles referenzieren, wie bisher. (c) Ab einer Schwelle referenzieren.],
  wahl: [(c) mit der Schwelle `read_size`, 64 KiB. Ein Wert, der mindestens so groß ist wie ein Lesevorgang, hält einen Puffer fest, der höchstens ein kleines Vielfaches von ihm selbst ist. Kleinere Werte kopiert msgpack, und das ist billig: Die Umwandlung in die Argumenttypen des Handlers, etwa `std::string`, kopiert sie ohnehin noch einmal.],
  beleg: [#ort("src/connection.cpp", "bool reference_large_payloads("). Test: „values above the reference threshold survive later reads“.],
)

Eine Grenze bleibt: Ist der Puffer nach einer sehr großen Nachricht gewachsen und wird danach wiederverwendet, kann ein späterer großer Wert diesen großen Puffer festhalten, bis zu etwa dem Doppelten von `max_message_size`.

== Nachrichten senden <kap-verbindung-senden>

#auszug("src/connection.cpp", "void connection::send(msgpack::sbuffer message) {", bis: "void connection::close() {")

Das Senden folgt einem verbreiteten Muster für Asio: einer Queue mit höchstens einem Schreibvorgang unterwegs.

#figure(
  cetz.canvas(length: 1cm, {
    import cetz.draw: *
    let namen = ([Antwort 3], [Antwort 1], [Antwort 4])
    for (i, n) in namen.enumerate() {
      let x = i * 2.3
      let c = if i == 0 { farbe.transport } else { farbe.nutzer }
      rect((x, 0), (x + 2.0, 0.7), fill: hell(c), stroke: 0.6pt + c, radius: 0.05)
      content((x + 1.0, 0.35), text(size: 8pt, n))
    }
    content((1.0, 1.0), text(size: 7.5pt, fill: farbe.transport)[vorn: wird geschrieben])
    line((1.0, 0), (1.0, -0.7), mark: (end: ">", fill: farbe.transport), stroke: 0.7pt + farbe.transport)
    content((1.0, -1.0), text(size: 7.5pt)[`async_write` → Socket])
    line((8.6, 0.35), (7.0, 0.35), mark: (end: ">", fill: black), stroke: 0.6pt)
    content((8.7, 0.35), anchor: "west", text(size: 7.5pt)[`send()` hängt hinten an])
  }),
  caption: [Die Schreib-Queue. Die vordere Nachricht bleibt in der Queue, bis ihr Schreiben fertig ist.],
) <abb-queue>

- `send()` hängt die Nachricht hinten an. War die Queue vorher leer, startet es das Schreiben. Sonst läuft schon ein Schreiben, und dessen Handler macht weiter.
- `write_next()` schreibt die vordere Nachricht mit `async_write`. Sie bleibt dabei in der Queue. Das hat zwei Zwecke: Ihr Puffer lebt, solange das Schreiben dauert, und eine nicht leere Queue sagt `send()`, dass schon geschrieben wird. Ein eigenes Flag braucht es nicht.
- Der Handler entfernt die geschriebene Nachricht und startet die nächste. Er hält mit `shared_from_this()` die Verbindung am Leben.
- Bei einem Fehler leert er die Queue und schließt die Verbindung. Die Leseschleife bemerkt das beim nächsten Lesen und beendet sich mit dem Fehler.

#entscheidung(
  [Höchstens ein `async_write` je Socket],
  lage: [Auf einer Verbindung senden viele Coroutinen: jeder Aufruf auf dem Client, jede Anfrage auf dem Server.],
  optionen: [(a) Jede Coroutine ruft selbst `async_write` auf. (b) Eine Queue, die nacheinander schreibt.],
  wahl: [(b). `async_write` ist eine zusammengesetzte Operation aus mehreren `async_write_some`. Zwei gleichzeitige `async_write` auf einem Socket können ihre Teile verschränken, und dann liegen auf der Leitung Bruchstücke zweier Nachrichten durcheinander. Das zerstört den Strom unrettbar.],
  beleg: [#ort("src/connection.cpp", "void connection::write_next() {")],
)

`std::deque` statt `std::vector` hat einen Grund: `write_next()` hält eine Referenz auf das vordere Element, während `send()` hinten anhängt. `push_back` auf einer `deque` macht Referenzen auf vorhandene Elemente nicht ungültig, auf einem `vector` schon. (Die Bytes selbst lägen auch bei einem `vector` sicher, weil `sbuffer` seinen Speicher beim Verschieben mitnimmt. Die Referenz auf das Objekt wäre aber hinfällig.)

`send()` auf einer geschlossenen Verbindung verwirft die Nachricht stillschweigend. Das ist kein Verlust von Information: Wer auf eine Antwort wartet, erfährt vom Schließen über die Leseschleife.

== Schließen

`close()` fährt den Socket in beide Richtungen herunter und schließt ihn, Fehler werden ignoriert. Ein laufendes `async_read_some` endet daraufhin mit `operation_aborted`, und die Leseschleife darüber beendet sich. `close()` ist das einzige Mittel, eine Verbindung zu beenden; Client und Server rufen es über `dispatch` auf dem Strand der Verbindung auf.

#fragen(
  [Warum zerlegt `receive()` zuerst und liest erst danach?],
  [Warum sind Unpacker und `message_size_` Mitglieder der Klasse und keine lokalen Variablen?],
  [Wozu dient `pending`, und warum ist es null, wenn die Nachricht vollständig ist?],
  [Wie konnten fünf Bytes den Unpacker 96 GiB anfordern lassen?],
  [Warum reicht eine Grenze für die Elementzahl, die aus der Nachrichtengröße abgeleitet ist, nicht aus?],
  [Was sieht der Aufrufer, wenn der Server eine Anfrage wegen ihrer Größe ablehnt, und warum?],
  [Warum verweisen nur Werte ab 64 KiB in den Lesepuffer?],
  [Warum darf auf einem Socket nur ein `async_write` gleichzeitig laufen?],
  [Warum bleibt die Nachricht während des Schreibens vorn in der Queue?],
)

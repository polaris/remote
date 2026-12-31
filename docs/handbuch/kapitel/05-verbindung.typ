#import "../../vorlage.typ": *

= Die Verbindung <kap-verbindung>

`detail::connection` macht aus einem Bytestrom einen Strom von msgpack-Nachrichten. Welcher Bytestrom das ist, weiß sie nicht: ein TCP-Socket, ein Unix Domain Socket, ein TLS-Strom oder ein Ende einer In-Memory-Pipe, alles hinter dem einen Typ `any_stream`. Jede Sitzung besitzt genau eine Verbindung, auf Client und Server gleich (@kap-sitzung). Die Verbindung hat drei Aufgaben: Nachrichten aus dem Bytestrom lösen, dabei Grenzen durchsetzen, und ausgehende Nachrichten so schreiben, dass sie sich nicht vermischen, und zwar möglichst viele auf einmal.

Dieses Kapitel ist das algorithmisch dichteste des Handbuchs. Seine letzten beiden Abschnitte zeigen, wie `any_stream` beliebige Ströme aufnimmt und wie die In-Memory-Pipe funktioniert, mit der Tests und Fuzzer ohne Netz auskommen.

== Schnittstelle

#auszug("include/remote/detail/connection.h", "/// A stream of msgpack messages over any connected byte stream.", bis: "};", markiert: ("void send(outgoing_message outgoing);", "void close_when_written();"))

Die Klasse ist absichtlich *nicht threadsicher*. Alle Methoden laufen auf dem Strand, den der Konstruktor bekommt: auf dem Client auf dem Strand von `client_impl`, auf dem Server auf einem Strand, den der Server für jede Verbindung neu anlegt. Weil auf einem Strand nie zwei Dinge gleichzeitig laufen, braucht `connection` keine Locks, weder für den Unpacker noch für die Schreib-Queue.

Der Strand muss nicht der Executor des Stroms sein. Ein Strom bringt seinen eigenen Executor mit: Ein Socket, den der Server annimmt, liegt auf dem Executor des Servers, eine Pipe auf dem, der `make_pipe` übergeben wurde. Die Verbindung sorgt selbst dafür, dass ihre Abschlüsse auf dem Strand laufen. Beim Lesen geschieht das von allein, weil die Coroutine, die `receive()` erwartet, auf dem Strand läuft und ihr Completion Handler deshalb den Strand als zugeordneten Executor hat. Beim Schreiben bindet `bind_executor(strand_, …)` den Handler an den Strand (@kap-grundlagen-compose).

Pro Verbindung gibt es genau einen Leser, die Leseschleife der Sitzung. `receive()` wird also nie zweimal gleichzeitig aufgerufen. Schreiben dagegen darf jeder, der auf dem Strand läuft, beliebig oft: `send()` stellt nur in die Queue.

== Der Konstruktor

#auszug("src/connection.cpp", "connection::connection(any_stream stream, boost::asio::any_io_executor strand, const options &opts)")

Der Konstruktor übernimmt Strom und Strand und gibt dem Unpacker eine Referenzfunktion und Grenzen mit (@kap-verbindung-referenzen, @kap-verbindung-grenzen). Mehr tut er nicht. Insbesondere setzt er keine Socket-Optionen, denn die Verbindung weiß nicht, ob unter ihr TCP liegt. Bis 0.3.0 setzte sie `TCP_NODELAY` selbst; seit 0.4.0 setzt es, wer den Socket anlegt.

#entscheidung(
  [`TCP_NODELAY` dort setzen, wo `remote` TCP-Sockets anlegt],
  lage: [RPC-Nachrichten sind klein und warten aufeinander: Eine Seite schickt eine Anfrage und wartet auf die Antwort. Seit 0.4.0 kennt die Verbindung ihren Strom nur noch als `any_stream`.],
  optionen: [(a) Die Voreinstellung lassen. Dann hält Nagles Algorithmus kleine Segmente zurück, bis das vorige bestätigt ist, und zusammen mit verzögerten ACKs des Empfängers kostet das bis zu einige zehn Millisekunden je Austausch. (b) Die Option weiter in der Verbindung setzen. Das ginge nur mit einer Typabfrage auf `any_stream`, und an Strömen des Nutzers wäre es ein ungefragter Eingriff. (c) Die Option dort setzen, wo `remote` den Socket selbst anlegt.],
  wahl: [(c): in `client_impl::open` nach dem Verbinden und in der Annahmeschleife des Servers, beide mit `disable_nagle` aus `detail/tcp.h` (bis 0.4.0 stand der Code zweimal da, F38). Scheitert das Setzen, ist das kein Fehler. Es passiert nur, wenn die Gegenstelle schon weg ist, und das meldet das erste Lesen ohnehin. Ströme, die der Nutzer mit `attach` oder `serve` übergibt, bleiben, wie er sie eingerichtet hat; bei einem TLS-Strom liegt es bei ihm, die Option auf dem Socket darunter zu setzen.],
  beleg: [#ort("include/remote/detail/tcp.h", "inline void disable_nagle(boost::asio::ip::tcp::socket &socket) {"), #ort("src/client.cpp", "disable_nagle(socket);"), #ort("src/server.cpp", "disable_nagle(socket);")],
)

== Nachrichten lesen: `receive()` <kap-verbindung-receive>

#auszug("src/connection.cpp", "boost::asio::awaitable<msgpack::object_handle> connection::receive() {", markiert: ("complete = unpacker_.next(handle);", "if (message_size_ + pending > max_message_size_) {", "co_await stream_.async_read_some("))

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

Die Reihenfolge ist wichtig. Ein einziges `async_read_some` kann mehrere Nachrichten auf einmal liefern, etwa wenn die Gegenseite im Pipelining viele Anfragen schickt. Was übrig bleibt, liegt im Puffer des Unpackers. Der nächste Aufruf von `receive()` findet die nächste Nachricht dann schon beim ersten `next()`, ohne den Strom anzufassen. Würde `receive()` zuerst lesen, wartete es auf neue Bytes, obwohl eine fertige Nachricht im Puffer liegt, und im schlimmsten Fall für immer, wenn die Gegenseite auf deren Antwort wartet.

=== Inkrementelles Zerlegen

`msgpack::unpacker::next()` ist inkrementell. Ist die Nachricht unvollständig, gibt es `false` zurück, *merkt sich aber, wie weit es gekommen ist*: wie tief es verschachtelt ist, welche Arrays schon angelegt sind, wie viele Elemente noch fehlen. Die Bytes, die es verarbeitet hat, gelten als verbraucht, und `nonparsed_size()` wird kleiner. Beim nächsten Aufruf setzt es an derselben Stelle fort. Deshalb ist der Unpacker ein Mitglied der Verbindung und keine lokale Variable: Sein Zustand muss die einzelnen Aufrufe von `receive()` überdauern.

=== Fehler übersetzen

`next()` wirft zwei Arten von Ausnahmen. `msgpack::size_overflow` kommt, wenn eine der Grenzen aus `limits_for()` verletzt ist. Alles andere ist ein `msgpack::unpack_error`, also ein kaputtes Format. `receive()` übersetzt beides in `system_error` mit einem Code von `remote`, sodass die Leseschleife nur eine Art von Ausnahme sieht.

#vorsicht[`size_overflow` erbt von `unpack_error`. Stünden die beiden `catch` in umgekehrter Reihenfolge, würde jede verletzte Grenze als `protocol_error` gemeldet. Clang warnt in diesem Fall, weil der zweite Handler nie erreicht würde.]

=== Die Größe zählen

msgpack selbst kennt keine Grenze für die Größe einer ganzen Nachricht. `receive()` zählt deshalb selbst mit, in zwei Teilen:

- *`message_size_`* summiert die Bytes, die der Unpacker für die aktuelle Nachricht verbraucht hat: die Differenz von `nonparsed_size()` vor und nach `next()`, über alle Durchläufe der Schleife.
- *`pending`* gleicht eine Eigenheit des Unpackers aus. Bei einem `str`, `bin` oder `ext` verbraucht er zunächst nur den Kopf und wartet, bis die *ganze* Nutzlast im Puffer liegt. Solange sie unvollständig ist, tauchen die schon gepufferten Bytes nicht in der Differenz auf. Ohne `pending` könnte eine Gegenseite einen String von 60 MiB stückweise schicken, und `message_size_` bliebe bei wenigen Bytes.

Ist die Nachricht vollständig, ist `pending` null: Die restlichen Bytes im Puffer gehören dann schon zur nächsten Nachricht. Die Prüfung steht *vor* dem nächsten Lesen. Eine Verbindung puffert also höchstens `max_message_size` plus einen Lesevorgang, bevor sie abbricht.

`message_size_` ist aus demselben Grund ein Mitglied wie der Unpacker: Der Zähler gehört zum Zustand des Zerlegens. Würde ein `receive()` mitten in einer Nachricht abgebrochen und erneut aufgerufen, stimmten Unpacker und Zähler weiter überein.

=== Ein Beispiel

Angenommen, die Anfrage `[0, 7, "echo", ["<100 KiB>"]]` kommt in zwei Lesevorgängen an, und `max_message_size` ist die Voreinstellung:

#figure(
  table(
    columns: (auto, auto, auto, 1fr, auto, 1fr),
    table.header[Runde][im Puffer][`next()`][verbraucht][`pending`][Folge],
    [1], [0 B], [false], [0], [0], [lesen: 64 KiB kommen],
    [2], [64 KiB], [false], [14 B: alles vor der Nutzlast des Strings], [≈ 64 KiB], [Grenze eingehalten, lesen],
    [3], [≈ 100 KiB], [*true*], [≈ 100 KiB: die Nutzlast des Strings], [0], [`message_size_` zurücksetzen, Nachricht zurückgeben],
  ),
  caption: [`receive()` bei einer Nachricht, die über zwei Lesevorgänge verteilt ankommt.],
)

Der Test „servers close connections that stream an oversized value“ prüft genau den Fall, den `pending` abdeckt: Er schickt den Kopf eines Strings von 1 MiB und dann 8 KiB Nutzlast an einen Server mit `max_message_size = 1024`.

=== Mehr Bytes lesen

`reserve_buffer(read_size)` sorgt für mindestens 64 KiB freien Platz. Dazu schiebt der Unpacker unverbrauchte Bytes an den Anfang seines Puffers oder legt einen neuen, größeren Puffer an. Der Strom liest *direkt in den Puffer des Unpackers*, ohne Zwischenkopie, auch durch `any_stream` hindurch, das genau diesen einen Puffer weiterreicht (@kap-verbindung-strom). `buffer_capacity()` kann größer als 64 KiB sein, dann wird auch mehr gelesen. `buffer_consumed(n)` teilt dem Unpacker mit, wie viele neue Bytes gültig sind.

`co_await … deferred` hält die Coroutine an, bis Daten da sind, und setzt sie auf dem Strand fort. Transportfehler kommen als `system_error` heraus: `eof`, wenn die Gegenstelle schließt, `connection_reset`, wenn die Verbindung abreißt, `operation_aborted`, wenn `close()` die Verbindung auf dieser Seite beendet.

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
      content((6.3 + w, y), anchor: "west", text(size: 8pt)[\+ `n` × 24 Bytes])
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

Seit 0.4.0 lesen beide Enden einer Verbindung mit demselben Code. Was bei einer verletzten Grenze geschieht, hängt deshalb nur davon ab, welche Seite die Nachricht liest:

- *Die lesende Seite* beendet ihre Sitzung mit `message_too_large` (@kap-sitzung-ende). Ihre eigenen Aufrufe, die auf dieser Verbindung noch warten, scheitern mit `message_too_large`. So sieht ein Client eine zu große Antwort.
- *Die sendende Seite* erfährt den Grund nicht. Aus einer abgelehnten Nachricht gibt es keine msgid, auf die sich antworten ließe, und die Verbindung ist ohnehin unbrauchbar: Der Rest der Nachricht steckt noch im Strom. Die lesende Seite schließt sie, und die wartenden Aufrufe der sendenden Seite scheitern mit einem Transportfehler wie `eof` oder `connection_reset`, wie bei jeder geschlossenen Verbindung. So sieht ein Client eine zu große Anfrage.

#entscheidung(
  [Grenzen für Elemente und Tiefe],
  lage: [Wenige Bytes konnten den Unpacker Gigabytes anfordern lassen. `max_message_size` allein begrenzt die Anforderung nicht.],
  optionen: [(a) Einen eigenen Parser schreiben, der erst bei Ankunft anfordert. Viel Code, und die Umwandlung `as<T>()` braucht trotzdem msgpack-Objekte. (b) Die `unpack_limit` von msgpack nutzen: Sie prüft beim Lesen des Kopfes, vor der Anforderung.],
  wahl: [(b), mit einer Option `max_elements` und fester Tiefe 32. Ein `size_overflow` wird zu `message_too_large`.],
  beleg: [#ort("src/connection.cpp", "msgpack::unpack_limit limits_for(const options &opts) {"). Tests: „servers close connections that announce more elements than max_elements“, „servers close connections that send arrays with more than max_elements“, „servers close connections that send values nested deeper than the depth limit“, „max_elements below the size of a message is treated as 4“, „clients reject responses with more elements than max_elements“.],
)

Der Test für die Tiefe enthält eine Lehre, die für alle Tests gilt. Seine erste Fassung schickte `[[[…nil]]]`, hundert Ebenen tief, und bestand auch ohne Grenze für die Tiefe: Das Objekt ist gültiges msgpack, aber kein msgpack-rpc, also schloss `parse_message` die Verbindung ohnehin. Die heutige Fassung verpackt die Verschachtelung in eine gültige Anfrage. Ohne Grenze antwortet der Server darauf mit `unknown_procedure`, mit Grenze schließt er die Verbindung. *Ein Test beweist erst etwas, wenn man ihn ohne die Korrektur hat scheitern sehen.*

Dieselbe Gegenprobe gibt es seit 0.4.0 für den Fuzzer `fuzz_receive`, der zufällige Bytes über eine Pipe in eine Verbindung schreibt (@kap-werkzeuge-fuzzing). Mit herausgenommenen Grenzen fand er den alten Fehler in einer Sekunde. Seine Eingabe ließ sich auf sieben Bytes verkleinern, `ff a7 dd 6d 65 73 73`. Die ersten beiden steuern nur den Harness: wie viele Bytes ein Lesevorgang höchstens bekommt und welche Grenzen gelten. Die Nachricht selbst sind die fünf Bytes `dd 6d 65 73 73`, der Kopf eines Arrays mit 1.835.365.235 Elementen. Das sind rund 41 GiB an `msgpack::object`, und weil die Zone von msgpack ihre Blockgröße verdoppelt, bis die Anforderung passt, verlangt sie 64 GiB vom Betriebssystem.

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
  lage: [Bis Version 0.2.0 verwies jeder String in den Puffer. Ein Server hielt jede laufende Anfrage am Leben, bis ihr Handler fertig war, und es gab keinen Gegendruck. Eine Anfrage von wenigen Bytes mit einem kurzen String hielt so einen ganzen Puffer von 64 KiB fest; tausend langsame Anfragen hielten 64 MiB.],
  optionen: [(a) Alles kopieren. Einfach, und die msgpack-Grenzen greifen wieder, aber große Werte liegen dann zweimal im Speicher, im Puffer und in der Zone. (b) Alles referenzieren, wie bisher. (c) Ab einer Schwelle referenzieren.],
  wahl: [(c) mit der Schwelle `read_size`, 64 KiB. Ein Wert, der mindestens so groß ist wie ein Lesevorgang, hält einen Puffer fest, der höchstens ein kleines Vielfaches von ihm selbst ist. Kleinere Werte kopiert msgpack, und das ist billig: Die Umwandlung in die Argumenttypen des Handlers, etwa `std::string`, kopiert sie ohnehin noch einmal.],
  beleg: [#ort("src/connection.cpp", "bool reference_large_payloads("). Test: „values above the reference threshold survive later reads“.],
)

Seit 0.4.0 begrenzt außerdem `max_in_flight`, wie viele Aufrufe einer Verbindung gleichzeitig laufen und damit Puffer festhalten können (@kap-sitzung-gegendruck). Eine Grenze bleibt: Ist der Puffer nach einer sehr großen Nachricht gewachsen und wird danach wiederverwendet, kann ein späterer großer Wert diesen großen Puffer festhalten, bis zu etwa dem Doppelten von `max_message_size`.

== Nachrichten senden <kap-verbindung-senden>

=== Eine Nachricht in zwei Teilen

Seit 0.4.0 bekommt die Verbindung keine fertigen Puffer mehr, sondern `outgoing_message`:

#auszug("include/remote/detail/protocol.h", "struct outgoing_message {", davor: 7)

msgpack-Werte begrenzen sich selbst (@kap-grundlagen-msgpack). Ein serialisierter Wert kann deshalb unverändert hinter einem Kopf stehen, im selben Puffer oder im nächsten Puffer eines Schreibvorgangs mit vielen Puffern. Die Sitzung packt für jede Nachricht nur den Kopf neu und hängt als Nutzlast an, was schon serialisiert vorliegt (@kap-protokoll-packen). Für eine Anfrage `add(1, 2)` mit der ID 7 kündigt der Kopf ein Array aus vier Elementen an und enthält die ersten drei, `94 00 07 a3 61 64 64`; das vierte Element, das Array der Argumente `92 01 02`, ist die Nutzlast, so wie `add(1, 2)` es beim Binden gepackt hat. Eine Antwort besteht aus dem Kopf `94 01 07 c0` und dem Ergebnis, wie der Handler es gepackt hat. Bis 0.3.0 wurden Kopf und Nutzlast für jede Nachricht in einen neuen Puffer kopiert.

Die beiden übrigen Felder tragen etwas mit, das mit der Nachricht leben soll:

- `shared_payload` folgt der Nutzlast und wird nur geteilt, nicht besessen. Ein Aufruf, der wiederholt werden darf, teilt so seine Argumente zwischen allen Versuchen; jeder Versuch bekommt nur einen neuen Kopf mit neuer ID (@kap-client-wiederholen).
- `keep_alive` wird freigegeben, sobald die Nachricht geschrieben oder verworfen ist. Die Sitzung hängt daran den Platz eines beantworteten Aufrufs, der so erst mit dem Schreiben der Antwort frei wird (@kap-sitzung-gegendruck), und eine Kopie des Tokens, das ihre Ablehnungen zählt (@kap-sitzung-ablehnungen).

Kopf und Nutzlast beginnen leer, mit `sbuffer{0}`, das nichts anfordert. Ein `msgpack::sbuffer` mit seiner Voreinstellung reserviert 8 KiB, und die Nachricht hält ihn, bis sie geschrieben ist. Bis 0.4.0 belegte so jede Nachricht in der Queue mindestens 16 KiB, auch eine Ablehnung aus einem Kopf von wenigen Bytes ohne Nutzlast (F35). Seither legt jeder, der einen Puffer füllt, ihn in passender Größe an (@kap-protokoll-packen), und wer einen Teil weglässt, schreibt ihn gar nicht hin, also `{.header = pack_cancel(msgid)}` und nicht `.payload = {}`: Das legte einen neuen `sbuffer` mit 8 KiB an. Im Benchmark änderte das den Durchsatz nicht.

=== Alles auf einmal schreiben

#auszug("src/connection.cpp", "void connection::send(outgoing_message outgoing) {", zeilen: 44, markiert: ("writing_.swap(queue_);", "boost::asio::async_write(stream_,", "fail(error_code_for(std::current_exception()));"))

Das Senden folgt einem verbreiteten Muster für Asio, einer Queue mit höchstens einem Schreibvorgang unterwegs, erweitert um das Sammeln (@abb-gather):

- `send()` hängt die Nachricht an `queue_` an. Läuft kein Schreibvorgang, startet es einen. Sonst macht der Handler des laufenden weiter.
- `write_queued()` nimmt *alles*, was in `queue_` steht, auf einmal: `swap` tauscht die beiden Vektoren, sodass die wartenden Nachrichten in `writing_` liegen und `queue_` leer ist. Dann legt es für jede Nachricht einen Puffer für den Kopf an und je einen für die Nutzlasten, sofern sie nicht leer sind, und schreibt alle Puffer mit einem einzigen `async_write`. Asio gibt die Puffer als einen sammelnden Schreibvorgang an das Betriebssystem weiter, bei einem Socket unter POSIX mit `sendmsg` und unter Windows mit `WSASend`, jeweils mit einem Array von Puffern; kopiert wird nichts.
- Während geschrieben wird, wächst nur `queue_`, nicht `writing_`. Die Nachrichten in `writing_` besitzen die Bytes, auf die `buffers_` zeigt, und ein nicht leeres `writing_` zeigt `send()` an, dass schon geschrieben wird. Ein eigenes Flag braucht es nicht.
- `async_write` kopiert die Pufferfolge, die es bekommt. Ein `std::span` über `buffers_` ist billig zu kopieren, und `buffers_` ändert sich nicht, solange geschrieben wird.
- Startet der Schreibvorgang nicht, fängt `write_queued()` die Ausnahme. Das kann Speichermangel beim Anlegen der Puffer sein oder ein Strom, der den Handler übernimmt und trotzdem wirft; jede andere Ausnahme eines Stroms macht schon `any_stream` zu dem Fehler, mit dem der Schreibvorgang endet (@kap-verbindung-strom-ausnahmen). Weitergeben darf `write_queued()` die Ausnahme nicht. Es läuft in dem, der sendet, oft in der Coroutine, die einen Aufruf bedient, und deren Abschluss-Handler verwirft Ausnahmen. Bis nach 0.4.0 blieb `writing_` dann gefüllt, `send()` hielt die Verbindung für beschäftigt, und sie schrieb nie wieder (F43). Jetzt leert der `catch` `writing_`, denn auf diese Nachrichten verweist kein Schreibvorgang, und schließt die Verbindung über `fail()` mit dem Fehlercode der Ausnahme. Die Leseschleife meldet ihn als Grund (Test „a connection whose stream throws when a response is written closes“).

#figure(
  cetz.canvas(length: 1cm, {
    import cetz.draw: *
    let teil(x, w, body, c) = {
      rect((x, 0), (x + w, 0.6), fill: hell(c), stroke: 0.6pt + c, radius: 0.04)
      content((x + w / 2, 0.3), text(size: 7pt, body))
    }
    content((0, 1.0), anchor: "west", text(size: 8pt, weight: "bold")[`writing_`: im Schreibvorgang unterwegs])
    teil(0.0, 1.1, [Kopf A], farbe.protokoll)
    teil(1.1, 1.7, [Argumente A], farbe.api)
    teil(3.1, 1.1, [Kopf B], farbe.protokoll)
    teil(4.2, 1.5, [Ergebnis B], farbe.server)
    teil(6.0, 1.9, [Fehler C, nur Kopf], farbe.fehler)
    content((9.0, 1.0), anchor: "west", text(size: 8pt, weight: "bold")[`queue_`: wartet])
    teil(9.0, 1.1, [Kopf D], farbe.protokoll)
    teil(10.1, 1.7, [Argumente D], farbe.api)
    line((13.2, 0.3), (11.9, 0.3), mark: (end: ">", fill: black), stroke: 0.6pt)
    content((13.3, 0.3), anchor: "west", text(size: 7.5pt)[`send()`])
    for (i, x) in (0.55, 1.95, 3.65, 4.95, 6.95).enumerate() {
      rect((x - 0.45, -1.4), (x + 0.45, -0.9), fill: white, stroke: 0.5pt + luma(120), radius: 0.04)
      content((x, -1.15), text(size: 6.5pt, font: schrift-code)[buf #(i + 1)])
      line((x, -0.9), (x, 0), mark: (end: ">", fill: luma(80)), stroke: 0.5pt + luma(80))
    }
    content((0, -1.8), anchor: "west", text(size: 8pt)[`buffers_`: fünf `const_buffer`, die in die Nachrichten zeigen #sym.arrow.r *ein* `async_write` #sym.arrow.r Strom])
  }),
  caption: [Das sammelnde Schreiben (Gather-Write). Was eingereiht wurde, während der vorige Schreibvorgang lief, geht zusammen hinaus, ohne in einen Puffer kopiert zu werden. Was während dieses Schreibvorgangs kommt, wartet in `queue_` auf den nächsten.],
) <abb-gather>

#auszug("src/connection.cpp", "void connection::written(const boost::system::error_code &ec) {", markiert: ("writing_.clear();",))

Ist der Schreibvorgang fertig, gibt `written()` die geschriebenen Nachrichten frei. Damit enden auch ihre `keep_alive`-Token: Die Plätze beantworteter Aufrufe werden frei, das Budget für Ablehnungen auch, und ein Stream, dessen Elemente sein Fenster füllten, darf weiter (@kap-streams-schreibfenster). Steht inzwischen wieder etwas in `queue_`, geht es sofort mit dem nächsten Schreibvorgang hinaus. Bei einem Fehler ruft `written()` `fail()` auf, wie `write_queued()`, wenn ein Schreibvorgang nicht startet:

#auszug("src/connection.cpp", "void connection::fail(const boost::system::error_code &ec) {")

`fail()` leert die Queue und schließt die Verbindung. War sie bis dahin offen, merkt es sich den Fehler in `write_error_`. Ein Lesen, das gerade wartet, endet dann mit `operation_aborted`, und die Leseschleife meldet statt dessen den Fehler des Schreibens, den sie über `write_error()` erfährt (@kap-fehler-verbindung). Ein Schreibvorgang, der scheitert, weil diese Seite die Verbindung schon geschlossen hat, ist Folge, nicht Ursache, und wird nicht gemerkt. Der Handler hält mit `shared_from_this()` die Verbindung am Leben, solange geschrieben wird.

Bis 0.3.0 lag die Queue in einer `std::deque`, weil das Schreiben eine Referenz auf das vordere Element hielt, während `send()` hinten anhängte. Seit das Schreiben ganze Schübe per `swap` übernimmt, hält niemand mehr eine Referenz in die Queue, und zwei Vektoren genügen. Der Tausch behält die Kapazität beider Vektoren, sodass im eingeschwungenen Zustand weder Queue noch Pufferliste Speicher anfordern.

#entscheidung(
  [Höchstens ein Schreibvorgang je Strom],
  lage: [Auf einer Verbindung senden viele: jeder Aufruf dieser Seite, jede Antwort auf einen Aufruf der anderen Seite, dazu Abbrüche und Kredit.],
  optionen: [(a) Jeder Sender ruft selbst `async_write` auf. (b) Eine Queue, die nacheinander schreibt.],
  wahl: [(b). `async_write` ist eine zusammengesetzte Operation aus mehreren `async_write_some`. Zwei gleichzeitige `async_write` auf einem Strom können ihre Teile verschränken, und dann liegen auf der Leitung Bruchstücke zweier Nachrichten durcheinander. Das zerstört den Strom unrettbar.],
  beleg: [#ort("src/connection.cpp", "void connection::write_queued() {")],
)

#entscheidung(
  [Sammeln statt einzeln schreiben, ohne zu kopieren],
  lage: [Im Pipelining warten oft viele Nachrichten, während ein Schreibvorgang läuft. Bis 0.3.0 schrieb die Verbindung eine Nachricht je Vorgang, jede zuvor in einen eigenen Puffer kopiert.],
  optionen: [(a) Einzeln schreiben, wie bisher: ein Systemaufruf und ein Abschluss je Nachricht. (b) Die wartenden Nachrichten in einen großen Puffer kopieren und den schreiben. (c) Einen Schreibvorgang mit vielen Puffern, die in die Nachrichten zeigen.],
  wahl: [(c). Kopf und Nutzlast bleiben, wo sie sind, und alles Wartende kostet zusammen einen Vorgang. Im Benchmark `bench_calls` (Median der Aufrufe je Sekunde aus fünf abwechselnden Läufen, @kap-werkzeuge-benchmark) stieg der Durchsatz mit 64 Aufrufen unterwegs von 37.765 auf 211.654, mit 16 Aufrufen zu je 64 KiB von 19.013 auf 29.290. Ein Aufruf nach dem anderen blieb bei rund 30.500: Dort wartet nie mehr als eine Nachricht.],
  beleg: [#ort("src/connection.cpp", "void connection::write_queued() {"). Test: „many concurrent calls are pipelined over one connection“.],
)

== Schließen

#auszug("src/connection.cpp", "void connection::close_when_written() {", zeilen: 14)

`close()` schließt den Strom sofort, über `close_stream` aus `transport.h` (@kap-verbindung-strom). Ein laufendes `async_read_some` endet daraufhin mit `operation_aborted`, und die Leseschleife darüber beendet sich. Ein laufender Schreibvorgang scheitert, und was in der Queue steht, verfällt.

`close_when_written()` schließt geordnet. Es setzt `closing_`, und `send()` verwirft von da an jede neue Nachricht, damit die Queue leer laufen kann. Läuft gerade kein Schreibvorgang, ist auch nichts eingereiht, denn `send()` startet ein Schreiben sofort; dann schließt es gleich. Sonst schließt `written()` die Verbindung, sobald der letzte Schreibvorgang fertig ist. Das braucht die auslaufende Sitzung beim sanften Stoppen eines Servers: Die Ablehnungen, die sie zuletzt noch eingereiht hat, sollen die andere Seite erreichen, bevor die Verbindung zugeht (@kap-sitzung-auslaufen). Der Test „connections write what they have queued before they close when asked to“ prüft das über eine Pipe, die weniger als eine Nachricht fasst.

`send()` auf einer geschlossenen Verbindung verwirft die Nachricht stillschweigend. Das ist kein Verlust von Information: Wer auf eine Antwort wartet, erfährt vom Schließen über die Leseschleife.

== Beliebige Byteströme: `any_stream` <kap-verbindung-strom>

=== Was ein Strom können muss

#auszug("include/remote/transport.h", "/// Holds for a connected byte stream that remote can send messages over:", bis: "        && (detail::has_close<Stream> || detail::has_lowest_layer<Stream> || detail::has_next_layer<Stream>);")

Ein Strom muss lesen und schreiben wie Asios `AsyncReadStream` und `AsyncWriteStream`, sich verschieben lassen und sich schließen lassen, selbst oder über den Socket, auf dem er aufbaut. Das erfüllen ein TCP-Socket, ein Unix Domain Socket, ein `ssl::stream` nach dem Handshake und ein Ende einer Pipe aus `make_pipe` (@kap-verbindung-pipe). `server::serve` und `client::attach` nehmen jeden solchen Strom (@kap-server-serve); TCP-Verbindungen legen Client und Server auch selbst an.

Schließen ist das Einzige, was `remote` über Lesen und Schreiben hinaus von einem Strom verlangt:

#auszug("include/remote/transport.h", "void close_stream(Stream &stream) noexcept {", davor: 3)

Ein Socket wird zuerst in beide Richtungen heruntergefahren, damit TCP sein FIN sofort schickt und nicht erst, wenn der letzte Deskriptor geschlossen wird. Ein geschichteter Strom wie ein TLS-Strom hat kein eigenes `close(ec)`; er wird über den Socket darunter geschlossen, ohne TLS-Shutdown. `if constexpr` mit den Concepts aus `transport.h` wählt den Weg zur Übersetzungszeit.

=== Ein Typ für alle Ströme

#auszug("include/remote/detail/any_stream.h", "/// Any stream that satisfies async_stream, behind one type.", zeilen: 25)

`any_stream` hat zwei Wege (@abb-any-stream). Ein TCP-Socket liegt direkt in einem `std::optional`, und Lesen und Schreiben rufen ihn ohne Umweg auf. Jeder andere Strom liegt hinter einer virtuellen Schnittstelle `base`, die das Template `model<Stream>` umsetzt. Die virtuellen Funktionen nehmen feste Typen: einen `mutable_buffer` zum Lesen, eine `buffer_list` zum Schreiben und einen `any_completion_handler`, der jeden Completion Handler aufnimmt, samt zugeordnetem Executor und Cancellation Slot.

#figure(
  diagram(
    spacing: (8mm, 9mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((1, 0), align(center)[*`connection`* \ #klein[liest und schreibt `stream_`]], name: <c>, fill: hell(farbe.transport), width: 36mm),
    node((1, 1), align(center)[*`any_stream`*], name: <a>, fill: hell(farbe.transport), width: 36mm),
    node((0, 2), align(center)[`std::optional<tcp::socket>` \ #klein[direkter Aufruf, kein Aufpreis]], name: <t>, fill: hell(farbe.client), width: 44mm),
    node((2, 2), align(center)[`std::unique_ptr<base>` \ #klein[virtueller Aufruf, \ `any_completion_handler`]], name: <b>, fill: hell(farbe.nutzer), width: 44mm),
    node((2, 3), align(center)[`model<Stream>` \ #klein[Unix-Socket, `ssl::stream`, \ `pipe_stream`, …]], name: <m>, fill: hell(farbe.nutzer), width: 44mm),
    edge(<c>, <a>, "-|>"),
    edge(<a>, <t>, "-|>", klein[TCP], label-side: right),
    edge(<a>, <b>, "-|>", klein[jeder andere Strom], label-side: left),
    edge(<b>, <m>, "-|>"),
  ),
  caption: [Die zwei Wege durch `any_stream`. TCP, der häufige Fall, zahlt nichts für die Typlöschung; andere Ströme zahlen etwa fünf Prozent Durchsatz bei kleinen Aufrufen.],
) <abb-any-stream>

#entscheidung(
  [Typlöschung mit Abkürzung für TCP],
  lage: [`serve` und `attach` sollen jeden Strom annehmen. Der Code, der liest, schreibt und Sitzungen führt, steht aber in `.cpp`-Dateien der Bibliothek.],
  optionen: [(a) `connection` und `session` als Templates über den Stromtyp. Dann stünde der ganze Kern in Headern und würde in jedem Programm für jeden Stromtyp neu übersetzt. (b) Jeden Strom hinter einer virtuellen Schnittstelle verbergen. Das kostet je Lesen und Schreiben einen indirekten Aufruf und einen typgelöschten Completion Handler mit typgelöschtem Executor, bei kleinen Aufrufen etwa fünf Prozent Durchsatz, auch bei TCP. (c) Wie (b), aber TCP-Sockets direkt halten.],
  wahl: [(c). TCP zahlt nichts, andere Ströme zahlen die fünf Prozent, und der Kern bleibt einmal übersetzt in der Bibliothek.],
  beleg: [#ort("include/remote/detail/any_stream.h", "class any_stream {"). Tests: „clients and servers talk over a pipe“, „clients and servers talk over Unix domain sockets“, „a server without an endpoint serves only the streams it is given“.],
)

#vorsicht[Der Konstruktor schließt `any_stream` selbst aus, *bevor* er `async_stream` prüft. `async_stream` verlangt `std::move_constructible`, und um das für `any_stream` zu prüfen, betrachtet der Compiler alle Konstruktoren, also auch diesen; ohne den Ausschluss vorab hinge die Prüfung von sich selbst ab. Die Teile einer Konjunktion von Constraints werden von links nach rechts geprüft, und ist einer nicht erfüllt, werden die folgenden nicht mehr geprüft. Darauf beruht die Reihenfolge.]

=== Viele Puffer durch eine virtuelle Funktion

Eine virtuelle Funktion kann kein Template sein. Für die Puffer eines Schreibvorgangs braucht sie deshalb einen festen Typ, und das ist `basic_buffer_list`: Sie kopiert bis zu `Capacity` Puffer by value in ein Array und lässt leere weg. Mehr darf sie fallen lassen, denn ein `write_some` darf weniger schreiben, als es bekommt; `async_write` setzt dann mit dem Rest fort.

#auszug("include/remote/detail/buffers.h", "/// As many buffers as Asio's async_write passes to one write_some,", zeilen: 8)

Zwei Größen gibt es aus zwei Gründen. `buffer_list` fasst 64 Puffer, so viele, wie `async_write` einem `write_some` auf einmal gibt; ein Gather-Write vieler Nachrichten braucht durch `any_stream` hindurch also nicht mehr Systemaufrufe als auf einem nackten Socket. `small_buffer_list` fasst 8 Puffer. Eine Operation, die so wenige hält, passt in die Speicherblöcke von etwa 1 KiB, die Asio von einer Operation zur nächsten wiederverwendet. `model` wählt die kleine Liste, wenn die Puffer hineinpassen:

#auszug("include/remote/detail/any_stream.h", "        void async_write_some(const buffer_list &buffers, handler_type handler) override {")

Gelesen wird immer nur in einen Puffer, den des Unpackers. `any_stream::async_read_some` reicht deshalb nur den ersten Puffer der Folge weiter (`first_buffer`). Den `try`-Block um den Aufruf des Stroms erklärt der nächste Abschnitt.

=== Ausnahmen beim Starten einer Operation <kap-verbindung-strom-ausnahmen>

Eine asynchrone Operation meldet ihre Fehler über den Handler. Werfen kann sie trotzdem, beim Starten, bevor sie den Handler übernommen hat. Ein Socket legt seine Operation mit dem Allocator des Handlers an, bevor er den Handler in sie verschiebt; fehlt der Speicher, wirft er `bad_alloc`. Ein eigener Strom kann werfen, was er will.

Bei `co_await` ist das tückisch. Asio startet die Operation, auf die eine Coroutine wartet, erst, wenn die Coroutine angehalten ist: `awaitable_frame_base::resume()` ruft nach `coro_.resume()` die Funktion auf, die die Operation startet, ohne `try`. Eine Ausnahme entsteht dort außerhalb des Rumpfs der Coroutine. Kein `catch` der Coroutine sieht sie, sie verlässt `run()` des `io_context`, und die Coroutine wird nie fortgesetzt. Für die Leseschleife hieß das bis nach 0.4.0: Die Verbindung blieb offen, kein wartender Aufruf scheiterte, und `session::run` gab keinen Grund zurück (F42).

`any_stream` lässt deshalb keine solche Ausnahme hinaus. Beide Operationen starten über `start`:

#auszug("include/remote/detail/any_stream.h", "    void start(Handler handler, Start start_operation) {", davor: 7, markiert: ("watched_handler<Handler> watched{std::move(handler), taken};", "throw;   // nothing is left here to complete", "complete_with(std::move(watched.handler()), std::current_exception(), get_executor());"))

`start` gibt dem Strom nicht den Handler selbst, sondern einen `watched_handler`, der ihn enthält. Ob der Strom ihn schon übernommen hat, verrät der erste Move:

#auszug("include/remote/detail/any_stream.h", "/// A completion handler that tells whether the operation it is given to has taken it: its first", bis: "};", markiert: ("*std::exchange(other.taken_, nullptr) = true;",))

Hat der Strom den Handler noch nicht übernommen, als er warf, schließt `complete_with` die Operation mit dem Fehlercode der Ausnahme ab, als hätte der Strom sie scheitern lassen: `bad_alloc` wird `errc::not_enough_memory`, jede andere fremde Ausnahme `errc::io_error` (`error_code_for`, @kap-fehler-verbindung). Die Leseschleife bekommt den Fehler wie jeden anderen aus `receive()`, nun im Rumpf der Coroutine, und beendet die Sitzung geordnet. Hat der Strom den Handler übernommen und wirft trotzdem, verletzt er die Regeln von Asio, und hier bleibt nichts abzuschließen: `start` wirft weiter. Beim Schreiben fängt `write_queued()` auch das (@kap-verbindung-senden); beim Lesen verlässt die Ausnahme dann weiterhin `run()`.

#auszug("include/remote/detail/any_stream.h", "void complete_with(Handler handler,", davor: 6)

Den Handler ruft `complete_with` nie direkt auf. Ein Handler darf nicht in der Funktion laufen, die seine Operation startet, sonst liefe er vor dem Code, der nach dem Start folgt, und womöglich mitten in einem Lock des Aufrufers. Asio kennt den Fall von Operationen, die sofort fertig sind, etwa einem Lesen in einen leeren Puffer, und gibt dafür jedem Handler einen zugeordneten _Immediate Executor_. Voreingestellt ist der Executor des Ein-/Ausgabe-Objekts mit der Eigenschaft `blocking.never`: `dispatch` reiht den Handler dort ein, statt ihn auszuführen, und von dort läuft er auf seinem eigenen Executor weiter, bei der Leseschleife also auf dem Strand. `complete_with` folgt diesem Weg, damit sich eine Operation, die beim Starten scheitert, verhält wie eine, die Asio sofort abschließt.

Der `watched_handler` darf nichts verbergen, was am Handler hängt. Asio fragt einen Handler über Assoziatoren nach seinem Executor, Allocator, Cancellation Slot und Immediate Executor. Eine partielle Spezialisierung von `boost::asio::associator` reicht jede dieser Fragen an den inneren Handler weiter:

#auszug("include/remote/detail/any_stream.h", "struct boost::asio::associator<Associator, remote::detail::watched_handler<Handler>, DefaultCandidate>", davor: 3)

Ohne sie legte der Socket die Operation nicht mit dem Allocator des Handlers an, und ein Abbruch erreichte sie nicht. Dasselbe gilt für den Hinweis, dass ein Handler eine laufende Operation fortsetzt, etwa als nächster Schritt eines `async_write`. Asio fragt danach über die freie Funktion `asio_handler_is_continuation` und reiht den Abschluss dann ohne Lock ein. `watched_handler` reicht auch diese Frage weiter, wie Asios eigene Hüllen `append` und `as_tuple` (#ort("include/remote/detail/any_stream.h", "bool asio_handler_is_continuation(watched_handler<Handler> *watched) {")). Der Test „a watched handler continues what the handler inside continues“ prüft das, denn ohne Weiterreichen bliebe alles richtig und würde nur langsamer. Im Benchmark unterschieden sich die Stände vor und nach der Änderung nicht.

Auf dem typgelöschten Weg steckt der `watched_handler` schon in einem `any_completion_handler`, wenn `model` den eigenen Strom aufruft; der Move dorthin hat `taken` bereits gesetzt. Ob der Strom den typgelöschten Handler übernommen hat, sieht `model` daran, dass er leer ist:

#auszug("include/remote/detail/any_stream.h", "        void async_read_some(boost::asio::mutable_buffer buffer, handler_type handler) override {", markiert: ("if (!handler) {",))

Scheitert schon das Anlegen des `any_completion_handler` am Speicher, ist `taken` noch nicht gesetzt, und `start` schließt mit dem ursprünglichen Handler ab. Die Tests „an operation that a stream throws from when it starts completes with the error code for that“ und „a socket operation that cannot allocate completes with not_enough_memory“ prüfen beide Wege; im zweiten scheitert die erste Speicheranforderung eines Allocators, den `bind_allocator` an den Handler bindet. Der Test „a connection whose stream throws when a read starts tells why it ended“ zeigt das Ganze an einer Verbindung, deren zweites Lesen wirft: Die Ausnahme verlässt `poll()` nicht mehr, und der Aufruf des Servers über diese Verbindung scheitert mit dem Code der Ausnahme.

#entscheidung(
  [Ausnahmen beim Starten in Fehlercodes verwandeln],
  lage: [Eine Operation kann beim Starten werfen, etwa `bad_alloc`. Bei `co_await` geschieht das außerhalb des Rumpfs der Coroutine; die Ausnahme verließe `run()` des `io_context`, und die Leseschleife stünde für immer (F42).],
  optionen: [(a) Hinnehmen und dokumentieren. (b) In der Leseschleife fangen. Das geht nicht: Die Ausnahme entsteht nach ihrem Rumpf, in der Maschinerie von Asio. (c) In `any_stream` fangen und die Operation mit dem Fehlercode abschließen, wenn der Handler noch da ist.],
  wahl: [(c). Jeder Strom läuft durch `any_stream`, also deckt eine Stelle beide Richtungen und alle Ströme ab, und die Leseschleife sieht den Fehler, wo sie Fehler erwartet. Ob der Handler noch da ist, verrät sein erster Move; was der Strom übernommen hat, kann nur er abschließen.],
  beleg: [#ort("include/remote/detail/any_stream.h", "void start(Handler handler, Start start_operation) {"). Tests: „an operation that a stream throws from when it starts completes with the error code for that“, „a socket operation that cannot allocate completes with not_enough_memory“, „a connection whose stream throws when a read starts tells why it ended“.],
)

== Die In-Memory-Pipe <kap-verbindung-pipe>

`remote::make_pipe(executor, capacity)` liefert die beiden Enden eines Bytestroms, der den Prozess nie verlässt. Was in ein Ende geschrieben wird, lässt sich am anderen lesen, wie bei einem verbundenen Socket, aber ohne Betriebssystem. Die Tests verbinden damit Client und Server, `fuzz_receive` schreibt darüber zufällige Bytes in eine Verbindung (@kap-werkzeuge-fuzzing), und ein Programm kann so einen Client mit einem Server im selben Prozess verbinden:

```cpp
auto [client_end, server_end] = remote::make_pipe(io.get_executor());
server.serve(std::move(server_end));
client.attach(std::move(client_end));
```

=== Wie sich eine Pipe verhält

#figure(
  cetz.canvas(length: 1cm, {
    import cetz.draw: *
    let ende(x, name) = {
      rect((x, -1.2), (x + 2.2, 1.2), fill: hell(farbe.transport), stroke: 0.7pt + farbe.transport, radius: 0.08)
      content((x + 1.1, 0.75), text(size: 8pt, weight: "bold", name))
      content((x + 1.1, 0.0), text(size: 7pt)[ein Lesen und \ ein Schreiben \ zur Zeit])
    }
    ende(0, [Ende 0])
    ende(11.0, [Ende 1])
    // pipe_state in the middle
    rect((2.8, -2.0), (10.4, 2.0), stroke: (paint: luma(120), dash: "dashed", thickness: 0.6pt), radius: 0.1)
    content((6.6, 2.3), text(size: 8pt)[`pipe_state`, geteilt, mit Mutex])
    // channel 0 -> 1
    rect((3.2, 0.5), (10.0, 1.5), fill: white, stroke: 0.5pt + luma(140), radius: 0.05)
    content((3.3, 1.25), anchor: "west", text(size: 7pt)[`first_to_second_`])
    rect((3.4, 0.6), (7.4, 1.0), fill: hell(farbe.api), stroke: 0.4pt + farbe.api)
    content((5.4, 0.8), text(size: 6.5pt)[ungelesene Bytes (höchstens `capacity`)])
    content((8.7, 0.8), text(size: 6.5pt)[wartendes \ Lesen/Schreiben])
    line((2.2, 1.0), (3.2, 1.0), mark: (end: ">", fill: black), stroke: 0.6pt)
    line((10.0, 1.0), (11.0, 1.0), mark: (end: ">", fill: black), stroke: 0.6pt)
    // channel 1 -> 0
    rect((3.2, -1.5), (10.0, -0.5), fill: white, stroke: 0.5pt + luma(140), radius: 0.05)
    content((3.3, -0.75), anchor: "west", text(size: 7pt)[`second_to_first_`])
    rect((5.8, -1.4), (9.8, -1.0), fill: hell(farbe.server), stroke: 0.4pt + farbe.server)
    content((7.8, -1.2), text(size: 6.5pt)[ungelesene Bytes (höchstens `capacity`)])
    content((4.5, -1.2), text(size: 6.5pt)[wartendes \ Lesen/Schreiben])
    line((11.0, -1.0), (10.0, -1.0), mark: (end: ">", fill: black), stroke: 0.6pt)
    line((3.2, -1.0), (2.2, -1.0), mark: (end: ">", fill: black), stroke: 0.6pt)
  }),
  caption: [Eine Pipe: zwei Enden, die sich einen Zustand mit zwei Kanälen teilen, einen je Richtung. Jeder Kanal hält ungelesene Bytes bis zur Kapazität und höchstens ein wartendes Lesen und ein wartendes Schreiben.],
) <abb-pipe>

Eine Pipe verhält sich wie ein Socket, soweit `remote` es braucht:

- Jede Richtung hält bis zu `capacity` ungelesene Bytes, voreingestellt 64 KiB. Ein Schreiben nimmt, was passt, mindestens ein Byte; ist der Kanal voll, wartet es, bis das andere Ende liest. Ein langsamer Leser bremst so den Schreiber, wie bei TCP. Der Test „a peer that does not read its responses stops the connection from reading“ beruht darauf.
- Ein Lesen nimmt, was da ist; ist der Kanal leer, wartet es.
- Schließt ein Ende, scheitern Lesevorgänge am anderen Ende mit `eof`, sobald die ungelesenen Bytes gelesen sind, und Schreibvorgänge dort mit `broken_pipe`. Die wartenden Operationen des schließenden Endes enden mit `operation_aborted`.
- Die beiden Enden dürfen von verschiedenen Threads benutzt werden; ein Mutex schützt den geteilten Zustand. Jedes Ende erlaubt ein Lesen und ein Schreiben zur Zeit, wie ein Socket; ein zweites scheitert mit `in_progress`.
- Wartende Operationen lassen sich einzeln abbrechen (Test „waiting pipe operations can be cancelled“). Der Abbruch-Handler hält den Zustand nur schwach, denn er kann die Pipe überleben.
- Ein Abschluss läuft nie innerhalb der Funktion, die ihn auslöst, sondern wird über den Executor der Pipe zum Executor des Handlers geschickt. Solange eine Operation wartet, zählt sie als ausstehende Arbeit dieses Executors, damit `io_context::run()` nicht zurückkehrt.

=== Der Kreis und der Dienst

Eine Pipe verwaltet die Operationen, die auf sie warten, selbst. Bei einem Socket ist das anders: Seine wartenden Operationen gehören dem `io_context`, und wer den `io_context` zerstört, zerstört sie mit. Der Unterschied wurde sichtbar, als die Tests unter Linux mit LeakSanitizer liefen. Wartet die Leseschleife einer Sitzung auf eine Pipe, entsteht ein Kreis aus Besitz (@abb-pipe-kreis). Zerstört man den `io_context`, bricht nichts diesen Kreis auf, und alles darin bleibt für immer im Speicher. Unter macOS fiel das nicht auf, weil Apples Clang kein LeakSanitizer hat.

#figure(
  diagram(
    spacing: (9mm, 8mm),
    node-stroke: 0.7pt,
    node-inset: 5pt,
    node-corner-radius: 3pt,
    edge-stroke: 0.8pt,
    node((0, 0), align(center)[Coroutine `session::run` \ #klein[Frame hält `self`]], name: <co>, fill: hell(farbe.sitzung), stroke: (paint: farbe.sitzung, dash: "dashed"), width: 38mm),
    node((2, 0), align(center)[*`session`*], name: <s>, fill: hell(farbe.sitzung), width: 30mm),
    node((2, 1), align(center)[*`connection`*], name: <c>, fill: hell(farbe.transport), width: 30mm),
    node((2, 2), align(center)[`any_stream` → `pipe_stream`], name: <p>, fill: hell(farbe.transport), width: 38mm),
    node((0, 2), align(center)[*`pipe_state`* \ #klein[wartendes Lesen mit Handler]], name: <st>, fill: hell(farbe.transport), width: 38mm),
    node((0, 3.2), align(center)[`pipe_service` \ #klein[kennt alle Pipes des Kontexts]], name: <sv>, fill: hell(farbe.nutzer), width: 38mm),
    edge(<co>, <s>, "-|>", klein[`shared_ptr`]),
    edge(<s>, <c>, "-|>"),
    edge(<c>, <p>, "-|>"),
    edge(<p>, <st>, "-|>", klein[`shared_ptr`]),
    edge(<st>, <co>, "-|>", klein[Handler setzt \ die Coroutine fort], label-side: left),
    edge(<sv>, <st>, "--|>", klein[beim Herunterfahren: \ Operationen zerstören], label-side: right),
  ),
  caption: [Der Kreis: Die wartende Operation besitzt über ihren Handler die Coroutine, die Coroutine die Sitzung und die Sitzung über Verbindung und Strom die Pipe, in der die Operation wartet. Der Dienst bricht ihn auf, wenn der Kontext herunterfährt.],
) <abb-pipe-kreis>

Seit 0.4.0 räumt ein Dienst des Execution Context auf, wie Asio es für seine eigenen I/O-Objekte tut. Jeder `pipe_state` meldet sich beim `pipe_service` seines Kontexts an. Fährt der Kontext herunter, sammelt der Dienst alle Pipes ein und ruft für jede `abandon()`:

#auszug("src/pipe.cpp", "    void abandon() {", davor: 3)

`abandon()` nimmt die wartenden Operationen unter dem Mutex heraus und zerstört sie erst danach, wenn die lokalen Variablen enden. Das Zerstören eines Handlers kann nämlich ein Ende der Pipe schließen, etwa weil die zerstörte Coroutine die letzte Sitzung besaß, und das Schließen sperrt den Zustand erneut. Operationen, die danach beginnen, enden sofort mit `operation_aborted`.

#entscheidung(
  [Ein Dienst des Execution Context räumt wartende Operationen ab],
  lage: [Wartet eine Operation auf eine Pipe, besitzt ihr Handler über die Sitzung die Pipe, und die Pipe besitzt die Operation. LeakSanitizer meldete diesen Kreis unter Linux, wenn ein Test seinen `io_context` mit wartenden Operationen zerstörte.],
  optionen: [(a) Den Nutzer verpflichten, beide Enden vor dem `io_context` zu schließen. Fehleranfällig, und bei Sockets beendet schon das Zerstören des `io_context` alle Operationen. (b) Den Kreis mit einem `weak_ptr` brechen, etwa zwischen Coroutine und Sitzung. Doch der Frame muss die Sitzung besitzen, sonst könnte sie verschwinden, während die Coroutine wartet (@kap-lebensdauer-coroutinen). (c) Wie Asio: ein `execution_context::service`, das beim Herunterfahren die wartenden Operationen zerstört, ohne ihre Handler aufzurufen.],
  wahl: [(c). Die Pipe verhält sich damit beim Zerstören des Kontexts wie ein Socket. Die Dokumentation von `pipe_stream` verlangt dafür wie bei Asios I/O-Objekten, dass beide Enden vor dem Kontext zerstört werden.],
  beleg: [#ort("src/pipe.cpp", "class pipe_service final : public boost::asio::execution_context::service {"). Test: „operations that wait on a pipe are destroyed with the execution context“.],
)

#fragen(
  [Warum zerlegt `receive()` zuerst und liest erst danach?],
  [Warum sind Unpacker und `message_size_` Mitglieder der Klasse und keine lokalen Variablen?],
  [Wozu dient `pending`, und warum ist es null, wenn die Nachricht vollständig ist?],
  [Wie konnten fünf Bytes den Unpacker 96 GiB anfordern lassen, und warum reicht eine Grenze für die Elementzahl, die aus der Nachrichtengröße abgeleitet ist, nicht aus?],
  [Was sieht der Aufrufer, wenn die andere Seite seine Nachricht wegen ihrer Größe ablehnt, und warum?],
  [Warum verweisen nur Werte ab 64 KiB in den Lesepuffer?],
  [Warum darf auf einem Strom nur ein Schreibvorgang gleichzeitig laufen, und wie gehen trotzdem viele Nachrichten auf einmal hinaus?],
  [Was geschieht, wenn ein Schreibvorgang nicht startet, und warum darf `write_queued()` die Ausnahme nicht weitergeben?],
  [Was unterscheidet `close()` von `close_when_written()`, und wer braucht das zweite?],
  [Warum hält `any_stream` einen TCP-Socket direkt und jeden anderen Strom hinter einer virtuellen Schnittstelle?],
  [Warum fängt `any_stream` Ausnahmen beim Starten einer Operation, statt sie der Leseschleife zu überlassen, und woran erkennt es, ob es die Operation noch abschließen kann?],
  [Warum braucht die In-Memory-Pipe einen Dienst ihres Execution Context, ein Socket aber nicht?],
)

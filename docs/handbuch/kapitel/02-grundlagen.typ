#import "../../vorlage.typ": *

= Grundlagen <kap-grundlagen>

`remote` setzt zwei Dinge voraus: das Format msgpack mit dem Protokoll msgpack-rpc darauf und Boost.Asio mit seinen Coroutinen. Dieses Kapitel erklärt von beiden genau so viel, wie nötig ist, um den Code zu verstehen. Wer beides kennt, kann es überspringen und bei Bedarf hierher zurückkehren.

== msgpack <kap-grundlagen-msgpack>

msgpack ist ein binäres Serialisierungsformat. Es kennt dieselben Arten von Werten wie JSON, also Zahlen, Strings, Arrays, Maps, `true`, `false` und `nil`, dazu Binärdaten (`bin`) und erweiterbare Typen (`ext`). Jeder Wert beginnt mit einem Byte, das seinen Typ angibt. Bei kleinen Werten steckt der Wert selbst oder die Länge mit in diesem Byte.

#figure(
  table(
    columns: (auto, auto, 1fr),
    table.header[Erstes Byte][Typ][Bedeutung],
    [`00`–`7f`], [positive fixint], [Die Zahl 0 bis 127 selbst, ein Byte insgesamt.],
    [`90`–`9f`], [fixarray], [Array mit 0 bis 15 Elementen; die Elemente folgen.],
    [`a0`–`bf`], [fixstr], [String mit 0 bis 31 Bytes; die Bytes folgen.],
    [`c0`], [nil], [Kein Wert.],
    [`cc`, `cd`, `ce`], [uint 8/16/32], [Vorzeichenlose Zahl, 1, 2 oder 4 Bytes folgen.],
    [`d9`, `da`, `db`], [str 8/16/32], [String; Länge in 1, 2 oder 4 Bytes, dann die Bytes.],
    [`dc`, `dd`], [array 16/32], [Array; Anzahl der Elemente in 2 oder 4 Bytes.],
    [`de`, `df`], [map 16/32], [Map; Anzahl der Paare in 2 oder 4 Bytes.],
    [`c4`–`c6`], [bin 8/16/32], [Binärdaten; Länge, dann die Bytes.],
  ),
  caption: [Die Typbytes von msgpack, die in diesem Handbuch vorkommen (Auswahl).],
) <tab-msgpack>

Das Array `[1, 2]` sind also drei Bytes: `92 01 02`. Der String `"add"` sind vier: `a3 61 64 64`.

=== Werte begrenzen sich selbst

Eine Eigenschaft von msgpack nutzt `remote` an mehreren Stellen: Jeder Wert trägt seine Länge in sich. Ein Leser weiß nach dem Typbyte und der Längenangabe, wo der Wert endet, ohne Trennzeichen und ohne äußeren Rahmen. Daraus folgen zwei Dinge:

- Man kann einen bereits serialisierten Wert unverändert an einen Puffer anhängen. `remote` serialisiert die Argumente eines Aufrufs einmal, beim Binden, und kopiert diese Bytes später nur noch in die fertige Nachricht (@kap-protokoll-packen).
- Ein Strom von msgpack-Werten braucht keine Längenpräfixe. Auf einer TCP-Verbindung folgt einfach eine Nachricht auf die nächste, der Empfänger zerlegt den Strom an den Wertgrenzen (@kap-verbindung).

=== Objekte, Zonen und Handles in msgpack-c

Die C++-Bibliothek msgpack-cxx (früher msgpack-c) zerlegt Bytes in einen Baum aus `msgpack::object`. Ein `object` ist klein, 24 Bytes: ein Typfeld und eine Union, die eine Zahl, einen Zeiger auf ein Array von Objekten oder einen Zeiger auf String-Bytes enthält. Ein `object` besitzt nichts. Alles, worauf es zeigt, liegt in einer *Zone*, einem Arena-Speicher, der nur als Ganzes freigegeben wird.

`msgpack::object_handle` bündelt ein Objekt mit der Zone, in der es liegt. Solange das Handle lebt, ist das Objekt gültig. Zerstört man das Handle, sind alle Zeiger in den Baum ungültig. Diese Regel bestimmt einen guten Teil der Lebensdauerfragen in `remote` (@kap-lebensdauer-msgpack).

#figure(
  cetz.canvas(length: 1cm, {
    import cetz.draw: *
    let box-at(x, y, w, h, body, c) = {
      rect((x, y), (x + w, y + h), fill: hell(c), stroke: 0.6pt + c, radius: 0.08)
      content((x + w / 2, y + h / 2), text(size: 8pt, body))
    }
    box-at(0, 2.2, 2.6, 0.9, [*`object_handle`*], farbe.protokoll)
    box-at(3.6, 2.2, 2.0, 0.9, [`object` \ #klein[ARRAY, 4]], farbe.protokoll)
    rect((3.2, -0.3), (11.2, 1.5), stroke: (paint: farbe.protokoll, dash: "dashed"), radius: 0.1)
    content((3.4, 1.3), anchor: "west", text(size: 8pt, fill: farbe.protokoll)[Zone (Arena)])
    box-at(3.6, 0.1, 3.4, 0.8, [4 × `object` \ #klein[0 · 7 · STR · ARRAY]], farbe.protokoll)
    box-at(7.4, 0.1, 1.6, 0.8, [`"add"`], farbe.protokoll)
    box-at(9.4, 0.1, 1.5, 0.8, [2 × `object`], farbe.protokoll)
    line((2.6, 2.65), (3.6, 2.65), mark: (end: ">", fill: black), stroke: 0.6pt)
    line((1.3, 2.2), (3.2, 1.2), mark: (end: ">", fill: black), stroke: 0.6pt)
    content((1.6, 1.55), text(size: 7.5pt)[besitzt])
    line((4.6, 2.2), (4.6, 0.9), mark: (end: ">", fill: black), stroke: 0.6pt)
    line((6.0, 0.9), (8.2, 0.9), mark: (end: ">", fill: black), stroke: 0.5pt)
    line((6.6, 0.1), (10.1, 0.1), mark: (end: ">", fill: black), stroke: 0.5pt)
  }),
  caption: [Die Anfrage `[0, 7, "add", [1, 2]]` nach dem Zerlegen. Das Handle besitzt die Zone; alle Objekte zeigen nur in sie hinein.],
) <abb-zone>

Zum Zerlegen eines Stroms gibt es `msgpack::unpacker`. Man schreibt empfangene Bytes in seinen Puffer und ruft `next()` auf. `next()` liefert `true` mit einem fertigen Handle, sobald ein ganzer Wert da ist, sonst `false`. Der Unpacker merkt sich, wie weit er gekommen ist, und setzt beim nächsten Aufruf dort fort. Wie `remote` das nutzt und welche Fallen darin liegen, beschreibt @kap-verbindung-receive.

Umgekehrt schreibt `msgpack::packer` Werte in einen Puffer, bei `remote` immer ein `msgpack::sbuffer`, einen wachsenden Byte-Puffer. `msgpack::pack(buffer, value)` serialisiert jeden Wert, für den msgpack eine Umwandlung kennt, und `object.as<T>()` wandelt ein Objekt zurück in einen C++-Typ. Passt der Typ nicht, wirft `as<T>()` die Ausnahme `msgpack::type_error`.

== msgpack-rpc <kap-grundlagen-rpc>

msgpack-rpc legt drei Nachrichten fest. Jede ist ein msgpack-Array, dessen erstes Element den Typ angibt:

#figure(
  table(
    columns: (auto, auto, 1fr),
    table.header[Nachricht][Aufbau][Bedeutung],
    [Anfrage], [`[0, msgid, method, params]`], [Ruft `method` (ein String) mit `params` (einem Array) auf. Die `msgid` ist eine 32-Bit-Zahl ohne Vorzeichen, die der Aufrufer wählt.],
    [Antwort], [`[1, msgid, error, result]`], [Antwort auf die Anfrage mit derselben `msgid`. Bei Erfolg ist `error` gleich `nil` und `result` das Ergebnis, bei einem Fehler umgekehrt.],
    [Benachrichtigung], [`[2, method, params]`], [Ein Aufruf ohne Antwort und ohne `msgid`.],
  ),
  caption: [Die drei Nachrichten von msgpack-rpc.],
) <tab-rpc>

Die Spezifikation lässt einiges offen, und jede Implementierung füllt diese Lücken auf ihre Weise. Für `remote` gilt:

- *Antworten in beliebiger Reihenfolge.* Die Spezifikation erlaubt es ausdrücklich, und `remote` nutzt es: Ein Server beantwortet eine Anfrage, sobald ihr Handler fertig ist. Deshalb braucht der Client die `msgid`, um Antworten zuzuordnen.
- *Form des Fehlerobjekts.* Die Spezifikation sagt nur, dass `error` nicht `nil` ist. `remote` schickt `[code, message]`, wobei `code` ein Wert aus `remote::error` ist, und versteht beim Empfang jedes Fehlerobjekt (@kap-protokoll-fehler).
- *Richtung.* Die Spezifikation erlaubt Anfragen in beide Richtungen. Bei `remote` fragt nur der Client und antwortet nur der Server.

== Asio: Ereignisschleife, Executor, Strand <kap-grundlagen-asio>

Boost.Asio ist die Bibliothek für asynchrone Ein- und Ausgabe, auf der `remote` aufbaut. Vier Begriffe genügen, um den Code zu lesen.

*`io_context`* ist die Ereignisschleife. Jede asynchrone Operation, etwa ein Lesen vom Socket, gehört zu einem `io_context`. Ist sie fertig, stellt der `io_context` ihren Completion Handler in eine Warteschlange. Threads, die `io_context::run()` aufrufen, arbeiten diese Warteschlange ab. Ruft nur ein Thread `run()` auf, läuft alles nacheinander. Rufen mehrere Threads `run()` auf, laufen Handler parallel.

*Executor* ist ein kleines Objekt, das beschreibt, wo Arbeit läuft. Der Executor eines `io_context` sagt: „auf irgendeinem Thread, der `run()` aufruft“. `remote` speichert Executoren als `boost::asio::any_io_executor`, eine Typlöschung über alle Executor-Typen.

*Strand* ist ein Executor, der garantiert, dass die Arbeit, die über ihn läuft, nie gleichzeitig ausgeführt wird, auch wenn mehrere Threads `run()` aufrufen. Was auf einem Strand läuft, braucht deshalb keine Locks, um gemeinsamen Zustand zu schützen. `boost::asio::make_strand(executor)` erzeugt einen neuen Strand. Ein Socket, der mit einem Strand als Executor angelegt wird, führt alle seine Completion Handler auf diesem Strand aus.

#figure(
  cetz.canvas(length: 1cm, {
    import cetz.draw: *
    let farben = (farbe.client, farbe.server, farbe.transport)
    let namen = ([Strand A], [Strand B], [Strand C])
    // Threads as rows, time to the right; each block is a handler on one strand.
    let bloecke = (
      (0, 0.0, 1.4, 0), (0, 1.6, 2.6, 1), (0, 2.8, 4.4, 0), (0, 4.6, 6.0, 2),
      (1, 0.2, 1.4, 1), (1, 1.6, 2.6, 2), (1, 4.6, 5.6, 0), (1, 5.8, 7.0, 1),
      (2, 0.4, 1.4, 2), (2, 2.8, 4.4, 1), (2, 6.2, 7.0, 0),
    )
    for t in range(3) {
      content((-0.2, -t * 0.8), anchor: "east", text(size: 8pt)[Thread #(t + 1)])
      line((0, -t * 0.8), (7.2, -t * 0.8), stroke: (paint: luma(200), thickness: 0.4pt))
    }
    for (t, a, b, s) in bloecke {
      rect((a, -t * 0.8 - 0.25), (b, -t * 0.8 + 0.25), fill: hell(farben.at(s)), stroke: 0.6pt + farben.at(s), radius: 0.05)
      content(((a + b) / 2, -t * 0.8), text(size: 7pt, namen.at(s)))
    }
    line((0, -2.15), (7.2, -2.15), mark: (end: ">", fill: black), stroke: 0.5pt)
    content((7.2, -2.4), anchor: "east", text(size: 7.5pt)[Zeit])
  }),
  caption: [Drei Threads betreiben denselben `io_context`. Handler verschiedener Strands laufen parallel; zwei Handler desselben Strands überlappen sich nie, auch wenn sie auf verschiedenen Threads laufen.],
) <abb-strands>

*Completion Handler* sind die Funktionen, die eine asynchrone Operation aufruft, wenn sie fertig ist. Asio gibt dafür eine Garantie, auf die sich `remote` an einer heiklen Stelle verlässt: *Ein Completion Handler wird nie innerhalb der Funktion aufgerufen, die die Operation startet oder beendet.* Startet man ein Lesen, kehrt der Aufruf zurück, bevor der Handler läuft, selbst wenn die Daten schon da sind. Bricht man einen Timer mit `cancel()` ab, stellt `cancel()` den Handler nur in die Warteschlange. @kap-nebenlaeufigkeit-fail zeigt, warum das wichtig ist.

Zwei Funktionen übergeben Arbeit an einen Executor: `post` stellt sie immer in die Warteschlange. `dispatch` führt sie sofort aus, wenn der aufrufende Thread schon im richtigen Executor läuft, etwa schon auf dem Strand, und stellt sie sonst in die Warteschlange. `remote` nutzt `dispatch` für `close()` und `notify()`.

== Coroutinen in Asio <kap-grundlagen-coroutinen>

Eine C++20-Coroutine ist eine Funktion, die `co_await`, `co_return` oder `co_yield` enthält. Sie kann sich an einem `co_await` unterbrechen und später an derselben Stelle fortsetzen. Ihre lokalen Variablen und Parameter liegen dafür nicht auf dem Stack, sondern in einem *Coroutinen-Frame* auf dem Heap.

Asio liefert dazu den Rückgabetyp `boost::asio::awaitable<T>`. Eine Funktion mit diesem Rückgabetyp ist eine Coroutine, die auf einem Executor läuft:

```cpp
boost::asio::awaitable<std::size_t> read_some(tcp::socket &socket, std::span<char> buffer) {
    std::size_t n = co_await socket.async_read_some(boost::asio::buffer(buffer), boost::asio::deferred);
    co_return n;
}
```

Wichtig für das Verständnis von `remote` sind fünf Eigenschaften:

+ *Eine `awaitable` startet nicht von selbst.* Ihr Aufruf legt nur den Frame an. Sie läuft erst, wenn jemand sie mit `co_await` erwartet oder mit `co_spawn` startet.
+ *`co_spawn(executor, awaitable, token)`* startet eine Coroutine auf einem Executor und meldet ihr Ende über das Token. Mit `boost::asio::detached` als Token interessiert das Ende niemanden. Die Coroutine läuft auf dem angegebenen Executor, bei `remote` meist ein Strand. Alles, was sie zwischen zwei `co_await` tut, läuft dann auf diesem Strand.
+ *Asynchrone Operationen in einer Coroutine* nehmen `boost::asio::deferred` oder `boost::asio::use_awaitable` als Token und werden mit `co_await` erwartet. Ein Fehler kommt als Ausnahme `boost::system::system_error` heraus. Mit `as_tuple(deferred)` bekommt man stattdessen den Fehlercode als Wert, ohne Ausnahme.
+ *Parameter werden in den Frame kopiert.* Nimmt eine Coroutine einen Parameter als Wert, lebt die Kopie so lange wie der Frame. Nimmt sie eine Referenz, liegt nur die Referenz im Frame, und das Objekt kann längst zerstört sein, wenn die Coroutine weiterläuft. Deshalb nehmen alle Coroutinen in `remote` ihre Objekte als `std::shared_ptr` per Wert (@kap-lebensdauer-coroutinen).
+ *Ein `co_await` ist ein möglicher Wechsel des Threads,* nicht aber des Strands. Eine Coroutine, die auf einem Strand gestartet wurde, setzt nach jedem `co_await` wieder auf diesem Strand fort.

== Completion Tokens <kap-grundlagen-tokens>

Jede asynchrone Operation von Asio nimmt als letztes Argument ein Completion Token. Das Token bestimmt, wie die Operation ihr Ende meldet, und damit auch, was die Funktion zurückgibt. Der Mechanismus dahinter heißt `async_result`. `remote` übernimmt ihn, indem es jede Operation mit `co_spawn` umsetzt und das Token an `co_spawn` weiterreicht.

#figure(
  table(
    columns: (auto, auto, 1fr),
    table.header[Token][Rückgabe von `async_call`][Wie man das Ergebnis bekommt],
    [Callback `[](std::exception_ptr, int)`], [`void`], [Der Callback wird mit Fehler und Ergebnis aufgerufen.],
    [`use_awaitable`], [`awaitable<int>`], [`co_await` in einer Coroutine; Fehler als Ausnahme.],
    [`deferred` (Voreinstellung)], [eine aufgeschobene Operation], [`co_await` in einer Coroutine, oder später mit einem anderen Token starten.],
    [`use_future`], [`std::future<int>`], [`get()` blockiert, Fehler als Ausnahme.],
    [`detached`], [`void`], [Gar nicht; das Ergebnis wird verworfen.],
  ),
  caption: [Dieselbe Operation mit verschiedenen Tokens, am Beispiel von `async_call` für `procedure<int(int, int)>`.],
) <tab-tokens>

Die *Signatur* einer Operation beschreibt, womit sie ihren Handler aufruft. Bei Asio ist das meist `void(error_code, T)`. `remote` meldet stattdessen `void(std::exception_ptr, T)`. Der Grund: Eine `error_code` kann nur einen Code tragen, aber ein Fehler vom Server bringt eine Meldung mit, etwa den Text der Ausnahme im Handler. In einer `system_error` hinter einem `exception_ptr` bleiben Code und Meldung zusammen (@kap-fehler).

Ohne Token gilt die Voreinstellung des Executors, bei `any_io_executor` ist das `deferred`. Deshalb funktioniert `co_await client.async_call(add(1, 2))` ohne Token in jeder Asio-Coroutine.

== Abbruch pro Operation <kap-grundlagen-abbruch>

Seit Boost 1.77 lässt sich jede asynchrone Operation einzeln abbrechen. Dazu verbindet man ihren Handler mit einem *Cancellation Slot*. Wird über das zugehörige Signal ein Abbruch ausgelöst, beendet sich die Operation mit `boost::asio::error::operation_aborted`. `co_spawn` reicht einen solchen Abbruch an die laufende Coroutine weiter, und die Coroutine reicht ihn an die Operation weiter, auf die sie gerade wartet.

Am bequemsten nutzt man das über die Operatoren aus `boost::asio::experimental::awaitable_operators`:

```cpp
boost::asio::steady_timer timer{executor, std::chrono::seconds{5}};
std::variant<int, std::monostate> result =
        co_await (client.async_call(add(1, 2), use_awaitable) || timer.async_wait(use_awaitable));
```

`a || b` startet beide, wartet auf die erste, die fertig wird, und bricht die andere ab. `a && b` wartet auf beide und bricht beide ab, sobald eine mit einem Fehler endet. Für `remote` heißt das: Ein Aufruf, der so abgebrochen wird, endet mit `operation_aborted`, und seine Antwort wird verworfen, falls sie später noch kommt (@kap-client-transact).

Ein Timer verhält sich beim Abbruch genauso: `steady_timer::async_wait` endet mit Erfolg, wenn die Zeit abgelaufen ist, und mit `operation_aborted`, wenn jemand `cancel()` aufruft oder die Operation über ihren Slot abbricht. Auf genau diesem Unterschied baut der Client sein Warten auf (@kap-client-timer).

#merke[Drei Garantien von Asio tragen den Entwurf von `remote`: Ein Strand führt nie zwei Dinge gleichzeitig aus. Eine Coroutine setzt nach `co_await` auf ihrem Executor fort. Ein Completion Handler läuft nie innerhalb der Funktion, die ihn auslöst.]

#fragen(
  [Warum kann `remote` die serialisierten Argumente unverändert in eine Nachricht kopieren?],
  [Was ist der Unterschied zwischen einem `msgpack::object` und einem `msgpack::object_handle`?],
  [Was garantiert ein Strand, und was garantiert er nicht?],
  [Was ist der Unterschied zwischen `post` und `dispatch`?],
  [Warum ist es gefährlich, wenn eine Coroutine einen Parameter als Referenz nimmt?],
  [Warum meldet `remote` Fehler als `std::exception_ptr` und nicht als `error_code`?],
  [Wie unterscheidet ein Timer zwischen „Zeit abgelaufen“ und „abgebrochen“?],
)

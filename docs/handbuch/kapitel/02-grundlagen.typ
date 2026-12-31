#import "../../vorlage.typ": *

= Grundlagen <kap-grundlagen>

`remote` setzt zwei Dinge voraus: das Format msgpack mit dem Protokoll msgpack-rpc darauf und Boost.Asio mit seinen Coroutinen. Dieses Kapitel erklärt von beiden genau so viel, wie nötig ist, um den Code zu verstehen. Dazu gehören zwei Teile von Asio, die erst mit 0.4.0 eine tragende Rolle bekommen haben: wie man mit `async_compose` eigene asynchrone Operationen baut, die sich an die Regeln von Asio halten, und wie der Abbruch einzelner Operationen funktioniert. Wer beides kennt, kann das Kapitel überspringen und bei Bedarf hierher zurückkehren.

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

- Ein bereits serialisierter Wert kann unverändert hinter einem anderen stehen. `remote` serialisiert die Argumente eines Aufrufs einmal, beim Binden, und schreibt diese Bytes später unverändert hinter den Kopf der Nachricht, ohne sie noch einmal zu kopieren. Kopf und Argumente dürfen sogar in verschiedenen Puffern liegen (@kap-protokoll-packen).
- Ein Strom von msgpack-Werten braucht keine Längenpräfixe. Auf einer Verbindung folgt einfach eine Nachricht auf die nächste, der Empfänger zerlegt den Strom an den Wertgrenzen (@kap-verbindung-receive).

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
  kind: image,
  caption: [Die Anfrage `[0, 7, "add", [1, 2]]` nach dem Zerlegen. Das Handle besitzt die Zone; alle Objekte zeigen nur in sie hinein.],
) <abb-zone>

Zum Zerlegen eines Stroms gibt es `msgpack::unpacker`. Man schreibt empfangene Bytes in seinen Puffer und ruft `next()` auf. `next()` liefert `true` mit einem fertigen Handle, sobald ein ganzer Wert da ist, sonst `false`. Der Unpacker merkt sich, wie weit er gekommen ist, und setzt beim nächsten Aufruf dort fort. Große Strings und Binärdaten muss er nicht in die Zone kopieren: Er kann auf seinen Lesepuffer zeigen, den die Zone dann am Leben hält. Wie `remote` das nutzt und welche Fallen darin liegen, beschreiben @kap-verbindung-receive und @kap-verbindung-referenzen.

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

- *Antworten in beliebiger Reihenfolge.* Die Spezifikation erlaubt es ausdrücklich, und `remote` nutzt es: Eine Seite beantwortet eine Anfrage, sobald ihr Handler fertig ist. Deshalb braucht der Aufrufer die `msgid`, um Antworten zuzuordnen.
- *Form des Fehlerobjekts.* Die Spezifikation sagt nur, dass `error` nicht `nil` ist. `remote` schickt `[code, message]`, wobei `code` ein Wert aus `remote::error` ist, und versteht beim Empfang jedes Fehlerobjekt (@kap-protokoll-fehler).
- *Richtung.* Die Spezifikation erlaubt Anfragen in beide Richtungen, und `remote` nutzt auch das: Auf beiden Enden einer Verbindung sitzt eine Sitzung, die Aufrufe schickt und annimmt (@kap-sitzung). Wer die Verbindung aufgebaut hat, spielt danach keine Rolle mehr (@kap-peer).
- *Erweiterungen.* Was die Spezifikation nicht vorsieht, den Abbruch eines Aufrufs und Ergebnisse aus vielen Elementen, ergänzt `remote` mit Benachrichtigungen unter reservierten Namen, die andere Implementierungen ignorieren (@kap-protokoll-erweiterungen).

== Asio: Ereignisschleife, Executor, Strand <kap-grundlagen-asio>

Boost.Asio ist die Bibliothek für asynchrone Ein- und Ausgabe, auf der `remote` aufbaut. Vier Begriffe genügen, um den Code zu lesen.

*`io_context`* ist die Ereignisschleife. Jede asynchrone Operation, etwa ein Lesen vom Socket, gehört zu einem `io_context`. Ist sie fertig, stellt der `io_context` ihren Completion Handler in eine Warteschlange. Threads, die `io_context::run()` aufrufen, arbeiten diese Warteschlange ab. Ruft nur ein Thread `run()` auf, läuft alles nacheinander. Rufen mehrere Threads `run()` auf, laufen Handler parallel. `run()` kehrt zurück, sobald keine Arbeit mehr aussteht.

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
  kind: image,
  caption: [Drei Threads betreiben denselben `io_context`. Handler verschiedener Strands laufen parallel; zwei Handler desselben Strands überlappen sich nie, auch wenn sie auf verschiedenen Threads laufen.],
) <abb-strands>

*Completion Handler* sind die Funktionen, die eine asynchrone Operation aufruft, wenn sie fertig ist. Asio gibt dafür eine Garantie, auf die sich `remote` an einer heiklen Stelle verlässt: *Ein Completion Handler wird nie innerhalb der Funktion aufgerufen, die die Operation startet oder beendet.* Startet man ein Lesen, kehrt der Aufruf zurück, bevor der Handler läuft, selbst wenn die Daten schon da sind. Bricht man einen Timer mit `cancel()` ab, stellt `cancel()` den Handler nur in die Warteschlange. @kap-nebenlaeufigkeit-fail zeigt, warum das wichtig ist. Wer selbst eine Operation baut, muss diese Garantie selbst einhalten (@kap-grundlagen-compose).

Zwei Funktionen übergeben Arbeit an einen Executor: `post` stellt sie immer in die Warteschlange. `dispatch` führt sie sofort aus, wenn der aufrufende Thread schon im richtigen Executor läuft, etwa schon auf dem Strand, und stellt sie sonst in die Warteschlange. `remote` nutzt `dispatch` überall, wo es auf einen Strand wechselt, etwa in `close()` und `notify()` des Clients und beim Start jedes Aufrufs. Wer schon auf dem Strand läuft, wie ein Handler, der die andere Seite zurückruft, kommt dadurch sofort an die Reihe, und sein Aufruf geht vor allem hinaus, was er danach sendet (@kap-nebenlaeufigkeit).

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
+ *`co_spawn(executor, awaitable, token)`* startet eine Coroutine auf einem Executor und meldet ihr Ende über das Token. Mit `boost::asio::detached` als Token interessiert das Ende niemanden. Alles, was die Coroutine zwischen zwei `co_await` tut, läuft auf diesem Executor. `remote` startet so die Leseschleife jeder Sitzung, die Coroutine jedes eingehenden Aufrufs, den Verbindungsaufbau und das sanfte Stoppen, jeweils auf einem Strand.
+ *Asynchrone Operationen in einer Coroutine* nehmen `boost::asio::deferred` oder `boost::asio::use_awaitable` als Token und werden mit `co_await` erwartet. Ein Fehler kommt als Ausnahme `boost::system::system_error` heraus. Mit `as_tuple(deferred)` bekommt man stattdessen den Fehlercode als Wert, ohne Ausnahme.
+ *Parameter werden in den Frame kopiert.* Nimmt eine Coroutine einen Parameter als Wert, lebt die Kopie so lange wie der Frame. Nimmt sie eine Referenz, liegt nur die Referenz im Frame, und das Objekt kann längst zerstört sein, wenn die Coroutine weiterläuft. Deshalb nehmen die Coroutinen in `remote` die Objekte, die sie am Leben halten müssen, als `std::shared_ptr` per Wert (@kap-lebensdauer-coroutinen).
+ *Ein `co_await` ist ein möglicher Wechsel des Threads,* nicht aber des Strands. Eine Coroutine, die auf einem Strand gestartet wurde, setzt nach jedem `co_await` wieder auf diesem Strand fort.

`co_yield` nutzt `remote` an einer Stelle: im Generator, mit dem ein Handler die Elemente eines Streams liefert. Ein Generator ist eine Coroutine anderer Art als `awaitable`. Er läuft nicht auf einem Executor, sondern Schritt für Schritt, jedes Mal, wenn jemand das nächste Element verlangt, und `co_await` ist in ihm verboten (@kap-streams-generator).

== Completion Tokens <kap-grundlagen-tokens>

Jede asynchrone Operation von Asio nimmt als letztes Argument ein Completion Token. Das Token bestimmt, wie die Operation ihr Ende meldet, und damit auch, was die Funktion zurückgibt. Der Mechanismus dahinter heißt `async_result`. `remote` übernimmt ihn auf zwei Wegen. `async_connect` und `async_stop` sind Coroutinen, die `co_spawn` mit dem Token startet. `async_call` und `async_next` sind Operationen, die `async_compose` aus einem Zustandsautomaten zusammensetzt (@kap-grundlagen-compose).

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
  caption: [Dieselbe Operation mit verschiedenen Tokens, am Beispiel von `async_call` für `procedure<"add", int(int, int)>`.],
) <tab-tokens>

Die *Signatur* einer Operation beschreibt, womit sie ihren Handler aufruft. Bei Asio ist das meist `void(error_code, T)`. `remote` meldet stattdessen `void(std::exception_ptr, T)`. Der Grund: Eine `error_code` kann nur einen Code tragen, aber ein Fehler der anderen Seite bringt eine Meldung mit, etwa den Text der Ausnahme im Handler. In einer `system_error` hinter einem `exception_ptr` bleiben Code und Meldung zusammen (@kap-fehler).

Ohne Token gilt die Voreinstellung des Executors, bei `any_io_executor` ist das `deferred`. Deshalb funktioniert `co_await client.async_call(add(1, 2))` ohne Token in jeder Asio-Coroutine.

== async_compose und zugeordnete Eigenschaften <kap-grundlagen-compose>

Ein Completion Handler ist mehr als eine Funktion. Er kann Eigenschaften mitbringen, die der Operation sagen, wie sie mit ihm umgehen soll. Asio nennt sie die *zugeordneten* Eigenschaften (associated characteristics). Drei davon sind für `remote` wichtig:

#figure(
  table(
    columns: (auto, 1fr, auto, auto),
    table.header[Eigenschaft][Bedeutung][Abfragen][Setzen],
    [zugeordneter Executor], [Wo der Handler laufen will. Ohne eigenen gilt der Executor, den die Operation als Voreinstellung nennt, etwa den ihres I/O-Objekts.], [`get_associated_executor`], [`bind_executor`],
    [zugeordneter Allocator], [Womit die Operation ihren Speicher belegt. Ohne eigenen liefert die Abfrage `std::allocator<void>`; Asio nimmt dann für seine Operationen einen Allocator, der Blöcke wiederverwendet, und `remote` ebenso.], [`get_associated_allocator`], [`bind_allocator`],
    [Cancellation Slot], [Worüber die Operation abgebrochen werden kann (@kap-grundlagen-abbruch). Ohne eigenen gibt es keinen Abbruch.], [`get_associated_cancellation_slot`], [`bind_cancellation_slot`],
  ),
  caption: [Die zugeordneten Eigenschaften eines Completion Handlers.],
) <tab-grundlagen-eigenschaften>

In einer Coroutine bringt der Handler, den `use_awaitable` oder `deferred` erzeugt, die Eigenschaften der Coroutine mit: ihren Executor und ihren Zustand für den Abbruch. Wer mit einem Callback aufruft, setzt sie selbst, etwa mit `bind_executor(strand, callback)`.

Eine asynchrone Operation, die sich an die Regeln von Asio hält, verspricht ihrem Handler fünf Dinge:

+ Sie ruft ihn auf seinem zugeordneten Executor auf.
+ Sie ruft ihn nie innerhalb der Funktion auf, die die Operation startet. Ist sie sofort fertig, stellt sie den Handler in die Warteschlange.
+ Sie belegt ihren Speicher mit dem zugeordneten Allocator und gibt ihn frei, *bevor* sie den Handler aufruft. So kann der Handler denselben Speicher für die nächste Operation wiederverwenden, und eine Kette von Operationen kommt mit einem Block aus.
+ Solange sie läuft, hält sie Arbeit auf dem Executor des Handlers, damit `io_context::run()` nicht zurückkehrt, während der Handler noch aussteht.
+ Sie lässt sich über den Cancellation Slot abbrechen, soweit sie die verlangte Art des Abbruchs unterstützt.

Wer diese Regeln von Hand einhält, schreibt viel Code. `async_compose` nimmt den größten Teil davon ab. Es bekommt ein Objekt mit der Logik der Operation, das Token und die Executoren, auf denen Arbeit zu halten ist, und ruft das Objekt mit einem Parameter `self` auf: der zusammengesetzten Operation selbst, die zugleich Handler ist. Startet die Logik eine Zwischenoperation, übergibt sie `std::move(self)` als deren Handler; ist die Zwischenoperation fertig, ruft Asio die Logik wieder auf, mit `self` und dem Ergebnis. `self.complete(...)` ruft am Ende den Handler des Aufrufers auf. Dazu kommen `self.get_executor()` und `self.get_allocator()` für die zugeordneten Eigenschaften und `self.reset_cancellation_state(filter)` für den Abbruch.

Ein kleines Beispiel, eine Operation, die zweimal eine Sekunde wartet:

```cpp
template<typename Token>
auto async_wait_twice(boost::asio::steady_timer &timer, Token &&token) {
    return boost::asio::async_compose<Token, void(boost::system::error_code)>(
            [&timer, waits = 0](auto &self, boost::system::error_code ec = {}) mutable {
                if (ec || waits == 2) {
                    self.complete(ec);                  // nur nach einer Zwischenoperation
                    return;
                }
                ++waits;
                timer.expires_after(std::chrono::seconds{1});
                timer.async_wait(std::move(self));      // self ist der Handler des Wartens
            },
            token, timer);
}
```

Zwei Feinheiten bestimmen, wie man solche Operationen schreibt, und `remote` hängt an beiden:

- *Der erste Schritt läuft dort, wo die Operation angestoßen wird.* `async_compose` ruft die Logik zum ersten Mal auf, sobald das Token die Operation anstößt: bei einem Callback oder `use_future` sofort, noch in `async_wait_twice`; bei `deferred` und `use_awaitable` erst, wenn eine Coroutine sie mit `co_await` erwartet. In jedem Fall läuft dieser Schritt auf dem Thread des Aufrufers; `async_compose` gibt ihn nicht erst an den Executor des Handlers. Erst die späteren Schritte laufen auf dem Executor, der `self` zugeordnet ist: dem des Handlers oder, wenn er keinen hat, dem ersten Executor, den man `async_compose` gegeben hat. Bei `co_await` fällt beides zusammen, denn der Thread der Coroutine betreibt deren Executor, und der ist zugleich der des Handlers. Bei einem Callback oder `use_future`, aufgerufen von einem beliebigen Thread, nicht.
- *`self.complete` ruft den Handler direkt auf.* Es stellt ihn nicht in eine Warteschlange. Wer schon im ersten Schritt fertig ist, etwa weil keine Verbindung besteht, darf `complete` deshalb nicht sofort aufrufen, sonst liefe der Handler, während die Operation noch angestoßen wird, bei einem Callback also innerhalb der initiierenden Funktion. Das Beispiel ist erst nach einer Zwischenoperation fertig und muss darauf nicht achten.

`remote` baut so zwei Operationen: `async_call` mit `call_op` und `async_next` mit `next_op`. Beide arbeiten auf zwei Executoren, und @abb-grundlagen-compose zeigt, wie sie wechseln. Der erste Schritt läuft beim Anstoßen auf dem Thread des Aufrufers: Er legt den Zustand mit dem Allocator des Handlers an, hält Arbeit auf dessen Executor und übergibt mit `dispatch` an den Strand der Verbindung. Dort wird die Anfrage gesendet und auf die Antwort gewartet. Ist sie da, geht die Operation auf den Executor des Handlers zurück, gibt den Zustand frei und ruft erst dann `self.complete`. Ein Aufruf, der sofort scheitert, nimmt denselben Weg zurück und endet deshalb nie innerhalb des Anstoßens, also auch nie innerhalb von `async_call`. Die Einzelheiten stehen in @kap-client-op und @kap-client-strandop.

#figure(
  sequenz(
    (([Thread des Aufrufers \ (in `async_call`)], farbe.nutzer), ([Strand der Verbindung], farbe.sitzung), ([Executor des Handlers], farbe.client)),
    (
      (0, 0, [`call_op::start`: Zustand mit dem Allocator des Handlers]),
      (0, 1, [`dispatch`: `begin_step`]),
      (1, 1, [Anfrage senden, auf den Timer warten]),
      (1, 1, [Antwort da: Timer abgebrochen, `wait_step`]),
      (1, 2, [`return_step`]),
      (2, 2, [`call_op::finish`: Zustand freigeben, `self.complete`]),
    ),
    breite: 4.6,
  ),
  kind: image,
  caption: [Die Wege eines Aufrufs zwischen den Executoren. Bei `co_await` sind die erste und die dritte Spalte derselbe Executor, der der Coroutine. Läuft der Aufrufer schon auf dem Strand, führt `dispatch` den nächsten Schritt sofort aus.],
) <abb-grundlagen-compose>

Dass `remote` die Regeln einhält, prüfen eigene Tests: „calls complete on the executor associated with their completion handler“, „calls allocate with the allocator associated with their completion handler“, „calls keep the executor of their completion handler busy“ und „calls that fail right away do not complete before async_call returns“.

#entscheidung(
  [Aufrufe mit `async_compose` statt mit `co_spawn`],
  lage: [Vor 0.4.0 war jeder Aufruf eine Coroutine, die `co_spawn` auf dem Strand der Verbindung startete. Sie endete auf dem Executor ihres Handlers, belegte ihren Zustand aber nicht mit dessen Allocator. Eine Operation im Sinne von Asio soll alle zugeordneten Eigenschaften ihres Handlers achten.],
  optionen: [(a) Bei `co_spawn` bleiben. (b) Eine Operation mit `async_compose`, die die zugeordneten Eigenschaften des Handlers achtet und selbst bestimmt, welche Arten des Abbruchs sie annimmt.],
  wahl: [(b). Ein Aufruf endet auf dem Executor seines Handlers, belegt Speicher mit dessen Allocator und gibt ihn vor dem Aufruf des Handlers frei, hält dessen Executor beschäftigt, solange er wartet, und nimmt terminalen und partiellen Abbruch an, totalen nicht. Der Preis ist ein Zustandsautomat statt einer geradlinigen Coroutine, verteilt auf die Schritte in `strand_op.h`.],
  beleg: [#ort("include/remote/detail/call.h", "return boost::asio::async_compose<Token, call_signature<Result>>")\; Commit d5b8258; die Tests oben.],
)

== Abbruch pro Operation <kap-grundlagen-abbruch>

Seit Boost 1.77 lässt sich jede asynchrone Operation einzeln abbrechen. Der Mechanismus hat zwei Teile. Ein `cancellation_signal` gehört dem, der abbrechen will. Sein `slot()` wird mit `bind_cancellation_slot` an den Handler einer Operation gebunden; die Operation legt dort, sobald sie startet, ihre eigene Funktion für den Abbruch ab. `signal.emit(type)` ruft diese Funktion auf, und zwar sofort, auf dem Thread, der `emit` aufruft. Signal und Slot sind nicht threadsicher: `emit` muss dort laufen, wo auch die Operation ihre Handler ausführt.

```cpp
boost::asio::cancellation_signal signal;
client.async_call(add(1, 2), boost::asio::bind_cancellation_slot(signal.slot(), callback));
// später, auf dem Executor des Callbacks:
signal.emit(boost::asio::cancellation_type::terminal);   // der Callback bekommt operation_aborted
```

=== Drei Arten des Abbruchs

Der Abbruch hat eine Art, und sie sagt, was der Abbrechende danach hinnehmen kann:

#figure(
  table(
    columns: (auto, 1fr),
    table.header[Art][Zusage nach einem erfolgreichen Abbruch],
    [terminal], [Das I/O-Objekt darf nur noch geschlossen oder zerstört werden. Die schwächste Zusage: Die Operation darf alles abbrechen, auch auf Kosten ihres Objekts.],
    [partiell], [Die Operation kann teilweise oder gar nicht gewirkt haben. Das Objekt ist danach in einem bekannten Zustand und kann weiter benutzt werden.],
    [total], [Die Operation hat nichts sichtbar bewirkt. Das Objekt ist im selben Zustand wie vor ihrem Start. Die stärkste Zusage.],
  ),
  caption: [Die Arten des Abbruchs, nach den Definitionen von Asio.],
) <tab-grundlagen-abbruch>

Wer abbricht, sagt mit der Art, welche Folgen er erträgt; jede Operation sagt, welche Arten sie erfüllen kann. Eine Operation, die einen Abbruch ohne sichtbare Folgen schafft, erfüllt auch die schwächeren Arten. Eine Operation, die das nicht kann, muss einen totalen Abbruch übergehen. Technisch ist die Art eine Bitmaske, und ein Filter der Operation lässt nur die Bits durch, die sie erfüllt: `enable_terminal_cancellation` nur terminal, `enable_partial_cancellation` terminal und partiell, `enable_total_cancellation` alle drei. Eine mit `async_compose` gebaute Operation nimmt von sich aus nur terminalen Abbruch an, eine mit `co_spawn` gestartete Coroutine ebenso; beide lassen sich umstellen.

#figure(
  table(
    columns: (auto, auto, 1fr),
    table.header[Operation][Nimmt an][Warum],
    [`async_call`], [terminal, partiell], [Ein abgebrochener Aufruf endet mit `operation_aborted`, aber die andere Seite kann den Handler schon ausgeführt haben. Keine Wirkung zusagen kann er nicht, also übergeht er einen totalen Abbruch.],
    [`stream::async_next`], [alle drei], [Ein abgebrochenes `async_next` nimmt kein Element und lässt den Stream, wie er war.],
    [`steady_timer::async_wait`], [alle drei], [Ein abgebrochenes Warten hat nichts bewirkt.],
    [Coroutine aus `co_spawn`], [terminal], [Voreinstellung von Asio; reicht den Abbruch an die Operation weiter, auf die sie gerade wartet.],
  ),
  caption: [Welche Arten des Abbruchs Operationen annehmen.],
)

Belegt ist das in #ort("include/remote/detail/call.h", "self.reset_cancellation_state(boost::asio::enable_partial_cancellation());") und #ort("include/remote/detail/stream_state.h", "self.reset_cancellation_state(boost::asio::enable_total_cancellation());") sowie in den Tests „calls support partial cancellation“, „calls ignore total cancellation“ und „a cancelled async_next leaves its stream as it was“.

=== Abbruch mit den Operatoren für Awaitables

Am bequemsten nutzt man den Abbruch über die Operatoren für Awaitables. Sie stehen im Namensraum `boost::asio::experimental::awaitable_operators`:

```cpp
boost::asio::steady_timer timer{executor, std::chrono::seconds{5}};
std::variant<int, std::monostate> result =
        co_await (client.async_call(add(1, 2), use_awaitable) || timer.async_wait(use_awaitable));
```

`a || b` startet beide und wartet, bis eine *ohne Fehler* endet; dann bricht es die andere ab, mit einem Abbruch, der alle drei Arten zulässt. `a && b` wartet auf beide und bricht die andere ab, sobald eine mit einem Fehler endet.

#vorsicht[`||` wartet auf die erste Operation, die ohne Fehler endet, nicht auf die erste, die überhaupt endet. Scheitert der Aufruf sofort, etwa mit `not_connected`, wartet der Ausdruck oben weiter auf den Timer und meldet nach fünf Sekunden den Timer als Sieger; den Fehler des Aufrufs sieht man nur, wenn beide scheitern. Für eine Zeitgrenze ist die eigene Zeitgrenze des Aufrufs meist die bessere Wahl, `add(1, 2).with_timeout(5s)`: Der Aufruf endet dann mit `timed_out` und meldet jeden anderen Fehler sofort.]

=== Was ein Abbruch in remote bewirkt

Ein Aufruf, der abgebrochen wird, endet beim Aufrufer mit `operation_aborted`. Seine Nachrichten-ID bleibt reserviert, bis die späte Antwort kommt, die die Sitzung dann verwirft (@kap-sitzung-ausgehend). Außerdem schickt die Sitzung `remote.cancel`, und die andere Seite bricht den Handler ab (@kap-sitzung-abbruch). Eine abgelaufene Zeitgrenze nimmt denselben Weg, endet aber mit `timed_out` (Test „calls cancelled by the caller report operation_aborted rather than timed_out“).

Auf der anderen Seite ist es wieder ein Abbruch pro Operation: Die Sitzung bindet an die Coroutine, die eine Anfrage bedient, ein `cancellation_signal` des `incoming_call`. `remote.cancel` löst es mit `cancellation_type::terminal` aus, die Coroutine reicht den Abbruch an die Operation weiter, auf die der Handler gerade wartet, und die endet mit `operation_aborted` (Test „cancelling a call cancels its handler on the other side“). Ein synchroner Handler kann nicht unterbrochen werden, aber `context::cancelled()` fragen (@kap-peer-kontext).

Ein Timer verhält sich beim Abbruch wie jede Operation: `steady_timer::async_wait` endet mit Erfolg, wenn die Zeit abgelaufen ist, und mit `operation_aborted`, wenn jemand `cancel()` aufruft oder die Operation über ihren Slot abbricht. Auf genau diesem Unterschied baut `remote` sein Warten auf: Der Timer eines wartenden Aufrufs läuft zur Frist ab, und die Antwort bricht ihn vorzeitig ab. So dient er zugleich als Uhr und als Signal (@kap-client-timer).

#merke[Drei Garantien von Asio tragen den Entwurf von `remote`: Ein Strand führt nie zwei Dinge gleichzeitig aus. Eine Coroutine setzt nach `co_await` auf ihrem Executor fort. Ein Completion Handler läuft auf seinem zugeordneten Executor und nie innerhalb der Funktion, die die Operation startet. Die dritte muss eine eigene Operation selbst einhalten; `async_compose` hilft dabei, nimmt sie aber nicht ganz ab.]

#fragen(
  [Warum kann `remote` die serialisierten Argumente unverändert hinter den Kopf einer Nachricht stellen?],
  [Was ist der Unterschied zwischen einem `msgpack::object` und einem `msgpack::object_handle`?],
  [Was garantiert ein Strand, was nicht, und wann führt `dispatch` Arbeit sofort aus, statt sie wie `post` einzureihen?],
  [Warum ist es gefährlich, wenn eine Coroutine einen Parameter als Referenz nimmt?],
  [Warum meldet `remote` Fehler als `std::exception_ptr` und nicht als `error_code`?],
  [Welche Eigenschaften kann ein Completion Handler zugeordnet haben, und was verspricht eine Operation, die sich an die Regeln von Asio hält?],
  [Auf welchem Thread läuft der erste Schritt einer mit `async_compose` gebauten Operation, auf welchem die späteren, und was folgt daraus für `self.complete`?],
  [Was unterscheidet terminalen, partiellen und totalen Abbruch, und warum nimmt `async_call` keinen totalen Abbruch an, `async_next` aber schon?],
)

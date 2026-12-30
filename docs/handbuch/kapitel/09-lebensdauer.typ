#import "../../vorlage.typ": *

= Lebensdauer und Speicher <kap-lebensdauer>

In asynchronem C++ sind die meisten schweren Fehler Fehler der Lebensdauer: Ein Objekt stirbt, während eine Operation noch darauf zugreifen will. Der Compiler hilft dabei kaum, und die Fehler zeigen sich selten und an anderer Stelle. Dieses Kapitel sammelt alle Stellen in `remote`, an denen die Lebensdauer eine Rolle spielt, und die Regel, die jede von ihnen absichert. Wer `remote` in einem Gespräch erklären soll, wird hierzu die meisten Fragen bekommen.

== Die Grundregel

*Wer wartet, besitzt.* Jede Coroutine und jeder Callback, der später weiterläuft, hält einen `std::shared_ptr` auf jedes Objekt, das er danach noch braucht. Nichts wird über eine Referenz oder einen rohen Zeiger über ein `co_await` hinweg benutzt, außer an Stellen, an denen ein anderer Mechanismus die Lebensdauer beweist. Diese Stellen sind unten einzeln begründet.

#figure(
  table(
    columns: (auto, 1fr, 1fr),
    table.header[Objekt][Wer es am Leben hält][Wo],
    [`client_impl`], [`client`, jede Coroutine (`self`), jeder `dispatch` (`shared_from_this`)], [`client.h`, `client.cpp`],
    [`server_impl`], [`server`, `accept`, `serve`, `handle_request`, `stop`], [`server.cpp`],
    [`connection`], [`client_impl::connection_` bzw. die Coroutinen `serve` und `handle_request`; jeder Schreib-Handler], [`connection.cpp`],
    [`pending_call`], [Der Frame von `transact`. Die Tabelle hat nur einen Zeiger, `scope_exit` entfernt ihn.], [`client.cpp`],
    [Zone einer Nachricht], [Das `object_handle`; beim Server bis zum Ende von `handle_request`, beim Client bis `call<Result>` umgewandelt hat], [beide],
    [Lesepuffer], [Der Unpacker, und jede Zone mit einem Verweis hinein], [`connection.cpp`],
    [Ausgehende Nachricht], [Die Schreib-Queue, bis das Schreiben fertig ist], [`connection.cpp`],
    [Handler des Nutzers], [`std::shared_ptr<Handler>` in jeder Kopie der `std::function`; während eines Aufrufs zusätzlich der Frame von `invoke`], [`server.h`],
    [Argumente einer Anfrage], [Das Tupel im Frame von `invoke`], [`server.h`],
  ),
  caption: [Wer was am Leben hält.],
) <tab-lebensdauer>

== Coroutinen und ihre Parameter <kap-lebensdauer-coroutinen>

Die Parameter einer Coroutine werden in ihren Frame kopiert. Für Werte ist das gut: Die Kopie lebt so lange wie der Frame. Für Referenzen und Zeiger ist es eine Falle, denn kopiert wird nur die Referenz. Das Objekt kann zerstört sein, wenn die Coroutine nach einem `co_await` weiterläuft.

```cpp
// Gefährlich: Was passiert, wenn der Aufrufer sein `text` zerstört, bevor send fertig ist?
boost::asio::awaitable<void> send(const std::string &text);
// Sicher: Die Kopie liegt im Frame.
boost::asio::awaitable<void> send(std::string text);
```

Dasselbe gilt für `this`. Eine nicht statische Methode als Coroutine hat `this` im Frame, ohne Besitz. Deshalb sind alle Coroutinen in `client_impl` und `server_impl` statisch und nehmen `std::shared_ptr<...> self` per Wert (@kap-architektur-pimpl).

clang-tidy setzt die Regel durch: `cppcoreguidelines-avoid-reference-coroutine-parameters` ist eingeschaltet. Zwei Stellen weichen bewusst ab und begründen es in einem Kommentar: `run` in `kv_client.cpp` und `worker` im Stresstest von `kv_store`. In beiden leben die Objekte in einer Funktion, die den `io_context` bis zum Ende laufen lässt, also länger als die Coroutine.

=== Fangende Lambdas als Coroutinen

Ein Lambda, das selbst eine Coroutine ist, hat eine eigene Falle: Seine Captures liegen im Lambda-Objekt, nicht im Frame. Stirbt das Lambda-Objekt, bevor die Coroutine fertig ist, zeigen alle Captures ins Leere. Die Prüfung `cppcoreguidelines-avoid-capturing-lambda-coroutines` ist in `.clang-tidy` abgeschaltet, weil `remote` solche Lambdas an zwei Stellen sicher benutzt:

- `kv_store` übergibt sie an `co_spawn(strand_, lambda, use_awaitable)`. `co_spawn` mit einem Funktionsobjekt hält dieses Objekt am Leben, bis die Coroutine fertig ist.
- Die Tests rufen sie sofort auf, etwa `f.run([&]() -> awaitable<T> { … }())`. Das Lambda ist ein temporäres Objekt, das bis zum Ende des vollständigen Ausdrucks lebt, und `run` lässt den `io_context` laufen, bis die Coroutine fertig ist, also innerhalb dieses Ausdrucks.

#vorsicht[Wer die Prüfung abschaltet, muss die Regel selbst kennen. Ein `co_spawn(ex, [&]() -> awaitable<void> { … }(), detached)` ist dagegen gefährlich: Hier wird das Lambda aufgerufen, bevor `co_spawn` es sieht, und das temporäre Lambda-Objekt stirbt am Ende der Zeile, lange bevor die Coroutine fertig ist.]

== Wenn der Nutzer seinen Griff zerstört

Was passiert, wenn ein `client` zerstört wird, während ein Aufruf wartet?

#figure(
  sequenz(
    (([Nutzer], farbe.nutzer), ([`client`], farbe.client), ([`client_impl`], farbe.client), ([`transact`], farbe.client), ([Leseschleife], farbe.client)),
    (
      (3, 3, [wartet, hält `self`], farbe.client),
      (4, 4, [wartet auf Daten, hält `self`], farbe.client),
      (0, 1, [`~client()`]),
      (1, 2, [`close()`: `dispatch`, hält `self`]),
      (1, 1, [`impl_` freigegeben, Griff tot], farbe.nutzer),
      (2, 2, [Verbindung schließen], farbe.client),
      (2, 4, [Lesen endet: `operation_aborted`]),
      (4, 3, [`fail_pending_calls` → `complete()`]),
      (3, 0, [Aufruf scheitert: `operation_aborted`]),
      (none, none, [letzter `shared_ptr` weg → `client_impl` zerstört]),
    ),
    breite: 3.0,
  ),
  caption: [Der Client wird zerstört, während ein Aufruf wartet. Niemand greift auf ein zerstörtes Objekt zu, weil jeder Beteiligte einen `shared_ptr` hält.],
) <abb-zerstoeren>

Der Destruktor blockiert nicht. Er bittet um das Schließen und kehrt zurück. Die Implementierung stirbt erst, wenn die letzte Coroutine fertig ist. Beim Server ist es genauso, mit `stop()` statt `close()`.

Eine Voraussetzung bleibt: Der `io_context` muss weiterlaufen, damit die Coroutinen ihr Ende erreichen. Wird der `io_context` selbst zerstört, zerstört er alle Handler in seiner Warteschlange, und mit ihnen die Frames der Coroutinen und die `shared_ptr` darin. Auch das ist sicher; es läuft dann nur kein Code mehr. Deshalb deklariert die Test-Fixture den `io_context` als erstes Mitglied: Mitglieder werden in umgekehrter Reihenfolge der Deklaration zerstört, der `io_context` also zuletzt, nach Client und Server.

== Der Speicher von msgpack <kap-lebensdauer-msgpack>

`msgpack::object` ist eine Sicht ohne Besitz. Alles, worauf es zeigt, liegt in der Zone seines `object_handle` oder im Lesepuffer, den diese Zone festhält (@kap-verbindung-referenzen). Daraus folgen drei Stellen im Code.

*Server.* `serve` übergibt jeder Anfrage-Coroutine das Handle mit:

#auszug("src/server.cpp", "    static boost::asio::awaitable<void> handle_request(std::shared_ptr<server_impl> self,", zeilen: 3)

Der Parameter `handle` wird nie benutzt, deshalb `[[maybe_unused]]`. Seine einzige Aufgabe ist, im Frame zu liegen und die Zone am Leben zu halten, solange `req.method` und `req.params` gebraucht werden. Das Verschieben des Handles in `serve` verschiebt nur den Zeiger auf die Zone; die Zone selbst bleibt, wo sie ist, und die Sichten in `req` bleiben gültig.

*Client.* Die Leseschleife legt das ganze Handle der Antwort im `pending_call` ab. `transact` gibt ein neues Handle zurück, das aus dem Ergebnisobjekt und der *verschobenen* Zone der Antwort besteht. So wandert der Besitz der Zone zu `call<Result>`, das erst dann mit `as<Result>()` in einen eigenständigen C++-Wert kopiert.

*Methodenname.* `request::method` ist seit Version 0.3.0 ein `std::string_view` in dieselbe Zone. Für ihn gilt dieselbe Regel wie für `params`.

#merke[Ein `msgpack::object` oder ein `string_view` aus einer Nachricht darf nie weiter reisen als das `object_handle` der Nachricht. Wer eine `request` in eine andere Coroutine gibt, gibt das Handle mit.]

== Der Zeiger auf `pending_call`

`pending_calls_` enthält `pending_call *`, Zeiger auf Objekte in Coroutinen-Frames. Das ist sicher, weil `scope_exit` den Eintrag auf jedem Weg aus `transact` entfernt, auch wenn der Frame zerstört wird, ohne dass die Coroutine je fortsetzt. Letzteres passiert, wenn der `io_context` stirbt, solange die Coroutine wartet: Dann zerstört er den Handler des Timers, mit ihm den Frame, und der Destruktor des `scope_exit` läuft. Ein `shared_ptr<pending_call>` wäre ebenfalls sicher, kostete aber eine Speicheranforderung je Aufruf; der Frame existiert ohnehin.

== Handler und Argumente auf dem Server

- `std::shared_ptr<Handler>` (@kap-server-typloeschung) hält den Handler, solange die `std::function` in `handlers_` existiert. `invoke` bekommt eine Kopie des `shared_ptr` als Parameter. Selbst wenn der Server zerstört würde, während ein Handler läuft, lebte dieser Handler bis zum Ende von `invoke`.
- `invoke` nimmt das Tupel der Argumente per Wert. Ein asynchroner Handler mit `const std::string &key` bindet seine Referenz an ein Element dieses Tupels im Frame von `invoke`, und das lebt über jedes `co_await` des Handlers hinweg.
- Fängt ein Handler selbst etwas per Referenz, etwa `[&store]` in `kv_server.cpp`, ist das Sache des Nutzers. Im Beispiel lebt `store` in `main` und damit länger als der `io_context`.

== Ausgehende Nachrichten

Eine Nachricht bleibt vorn in der Schreib-Queue, bis ihr `async_write` fertig ist; der Puffer, auf den `async_write` zeigt, lebt so lange. Der Handler des Schreibens fängt `shared_from_this()`, damit die Verbindung selbst nicht stirbt, solange ein Schreiben läuft, auch wenn sonst niemand sie mehr hält.

== Speicher je Verbindung

#figure(
  table(
    columns: (auto, 1fr),
    table.header[Posten][Größe und Schranke],
    [Lesepuffer], [Mindestens 64 KiB; wächst bis etwa `max_message_size` plus einen Lesevorgang. Festgehaltene Puffer (große Werte laufender Anfragen) kommen hinzu.],
    [Zonen laufender Nachrichten], [Je Nachricht etwa 24 Bytes je Element plus kopierte kleine Werte. Angefordert, aber unberührt, höchstens etwa 1,5 GiB Adressraum je Nachricht mit den Voreinstellungen (@kap-verbindung-grenzen).],
    [Schreib-Queue], [Alle Antworten, die noch nicht geschrieben sind. Unbegrenzt.],
    [Laufende Anfragen (Server)], [Je Anfrage Frame, Handle und Argumente. Unbegrenzt.],
  ),
  caption: [Was eine Verbindung an Speicher belegt.],
)

Die letzten beiden Zeilen sind die wichtigste offene Grenze: Es gibt keinen Gegendruck. Ein Client, der schneller Anfragen schickt, als er Antworten liest, lässt den Server Anfragen und Antworten puffern, ohne Schranke. @kap-ausblick beschreibt, wie sich das beheben ließe.

#fragen(
  [Warum nehmen die Coroutinen `std::shared_ptr<…> self` per Wert statt `this` zu benutzen?],
  [Warum ist ein fangendes Lambda als Coroutine gefährlich, und warum ist es in `kv_store` sicher?],
  [Was passiert Schritt für Schritt, wenn ein `client` zerstört wird, während ein Aufruf wartet?],
  [Warum hat `handle_request` einen Parameter, den es nie benutzt?],
  [Warum ist der rohe Zeiger auf `pending_call` in der Tabelle sicher, auch wenn der `io_context` zerstört wird?],
  [Warum ist der `io_context` das erste Mitglied der Test-Fixture?],
  [Welche Teile des Speichers einer Verbindung sind nicht begrenzt?],
)

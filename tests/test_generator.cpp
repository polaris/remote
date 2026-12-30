#include <remote/generator.h>

#include <catch2/catch_test_macros.hpp>

#include <optional>
#include <stdexcept>
#include <string>
#include <utility>

namespace {

remote::generator<int> count_to(int n) {
    for (int i = 0; i < n; ++i) {
        co_yield i;
    }
}

// What a traced generator did: how often its body started, and whether its local variable has
// been destroyed.
struct trace {
    int started = 0;
    bool destroyed = false;
};

// Notes in a trace that it has been destroyed.
class sentinel {
public:
    explicit sentinel(trace *t) noexcept
            : trace_{t} {
    }

    sentinel(const sentinel &) = delete;
    sentinel &operator=(const sentinel &) = delete;
    sentinel(sentinel &&) = delete;
    sentinel &operator=(sentinel &&) = delete;

    ~sentinel() { trace_->destroyed = true; }

private:
    trace *trace_;
};

remote::generator<int> traced(trace *t) {
    ++t->started;
    const sentinel local{t};
    co_yield 1;
    co_yield 2;
}

remote::generator<int> fail_after_one() {
    co_yield 1;
    throw std::runtime_error{"broken"};
}

remote::generator<std::string> words() {
    co_yield "converted";
    const std::string copied = "copied";
    co_yield copied;
    co_yield std::string{"moved"};
}

}   // namespace

TEST_CASE("generators yield their items in order, then nothing", "[generator]") {
    remote::generator<int> numbers = count_to(3);
    CHECK(numbers.next() == 0);
    CHECK(numbers.next() == 1);
    CHECK(numbers.next() == 2);
    CHECK(numbers.next() == std::nullopt);
    CHECK(numbers.next() == std::nullopt);
}

TEST_CASE("generators run only when an item is asked for", "[generator]") {
    trace t;
    remote::generator<int> numbers = traced(&t);
    CHECK(t.started == 0);
    CHECK(numbers.next() == 1);
    CHECK(t.started == 1);
}

TEST_CASE("generators rethrow what escapes their body, then end", "[generator]") {
    remote::generator<int> numbers = fail_after_one();
    CHECK(numbers.next() == 1);
    CHECK_THROWS_AS(numbers.next(), std::runtime_error);
    CHECK(numbers.next() == std::nullopt);
}

TEST_CASE("destroying a generator that has not ended destroys its local variables", "[generator]") {
    trace t;
    {
        remote::generator<int> numbers = traced(&t);
        CHECK(numbers.next() == 1);
        CHECK(!t.destroyed);
    }
    CHECK(t.destroyed);
}

TEST_CASE("generators move their body along", "[generator]") {
    trace first;
    trace second;
    remote::generator<int> a = traced(&first);
    CHECK(a.next() == 1);

    remote::generator<int> b = std::move(a);
    CHECK(b.next() == 2);
    // A moved-from generator yields nothing, like a default-constructed one.
    CHECK(a.next() == std::nullopt);  // NOLINT(bugprone-use-after-move)

    // Assigning destroys the body that the generator had.
    b = traced(&second);
    CHECK(first.destroyed);
    CHECK(b.next() == 1);
}

TEST_CASE("default-constructed generators yield nothing", "[generator]") {
    remote::generator<int> empty;
    CHECK(empty.next() == std::nullopt);
}

TEST_CASE("generators yield what converts to their items", "[generator]") {
    remote::generator<std::string> items = words();
    CHECK(items.next() == "converted");
    CHECK(items.next() == "copied");
    CHECK(items.next() == "moved");
    CHECK(items.next() == std::nullopt);
}

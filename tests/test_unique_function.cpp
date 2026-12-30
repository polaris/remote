#include <remote/detail/unique_function.h>

#include <catch2/catch_test_macros.hpp>

#include <array>
#include <memory>
#include <utility>

using remote::detail::unique_function;

TEST_CASE("unique_function calls the callable it holds", "[unique_function]") {
    const unique_function<int(int)> empty;
    CHECK(!empty);

    int calls = 0;
    unique_function<int(int)> twice = [&calls](int x) {
        ++calls;
        return 2 * x;
    };
    REQUIRE(twice);
    CHECK(twice(21) == 42);
    CHECK(calls == 1);
}

TEST_CASE("unique_function calls the callable as non-const", "[unique_function]") {
    const unique_function<int()> counter = [n = 0]() mutable { return ++n; };
    CHECK(counter() == 1);
    CHECK(counter() == 2);
}

TEST_CASE("unique_function holds callables that cannot be copied", "[unique_function]") {
    unique_function<int()> f = [p = std::make_unique<int>(7)] { return *p; };
    const unique_function<int()> g = std::move(f);
    CHECK(!f);   // NOLINT(bugprone-use-after-move, clang-analyzer-cplusplus.Move): moved-from wrappers are empty
    CHECK(g() == 7);
}

TEST_CASE("unique_function destroys its callable exactly once", "[unique_function]") {
    // A shared_ptr fits into the wrapper; together with the array, the callable does not, and
    // the wrapper allocates it. Both ways must move and destroy the callable correctly.
    auto owner = std::make_shared<int>(0);
    SECTION("stored inline") {
        unique_function<void()> f = [owner] {};
        CHECK(owner.use_count() == 2);
        unique_function<void()> g = std::move(f);
        CHECK(owner.use_count() == 2);
        g = [] {};
        CHECK(owner.use_count() == 1);
    }
    SECTION("stored on the heap") {
        const std::array<long, 8> padding{};
        unique_function<long()> f = [owner, padding] { return padding.back(); };
        CHECK(owner.use_count() == 2);
        unique_function<long()> g;
        g = std::move(f);
        CHECK(g() == 0);
        CHECK(owner.use_count() == 2);
        g = unique_function<long()>{};
        CHECK(owner.use_count() == 1);
    }
    CHECK(owner.use_count() == 1);
}

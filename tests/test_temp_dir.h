#pragma once

// Scratch directory for a test fixture. The process id keeps two concurrent
// runs of the suite (separate build trees, or separate checkouts) from
// deleting each other's files, which a name built from the suite and test
// alone would not.

#include <gtest/gtest.h>
#include <unistd.h>

#include <filesystem>
#include <string>

namespace homedeck::testing {

inline std::filesystem::path UniqueTestDir(const std::string& prefix) {
    return std::filesystem::path(::testing::TempDir()) /
           (prefix + std::to_string(::getpid()) + "_" +
            ::testing::UnitTest::GetInstance()->current_test_info()->name());
}

}  // namespace homedeck::testing

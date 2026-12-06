// Test-only shared-library entry point for the same inference workload inside a disposable Jellyfin host.
#include <fstream>
#include "../../worker/harrier.cpp"

extern "C" int run_harrier(const char *model, const char *input, const char *output) {
    std::ifstream source(input);
    std::ofstream result(output, std::ios::binary);
    return source && result ? encode(model, source, result) : 2;
}

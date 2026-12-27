// Build against the client-pinned llama.cpp b12939. Input: one UTF-8 document per line.
// Output: 640 (270M) or 1024 (0.6B) IEEE754 little-endian floats per document.
#include <llama.h>
#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <iostream>
#include <string>
#include <vector>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <fcntl.h>
#include <io.h>
#include <filesystem>
#endif

static int encode(const char *weights, bool query, std::istream &input, std::ostream &output) {
    static_assert(std::endian::native == std::endian::little && sizeof(float) == 4);
    llama_log_set([](ggml_log_level, const char *, void *) {}, nullptr);
#ifdef _WIN32
    // Load only the CPU backends installed alongside this executable.
    std::wstring path(32768, L'\0');
    const auto size = GetModuleFileNameW(nullptr, path.data(), DWORD(path.size()));
    if (!size || size >= path.size()) return 3;
    path.resize(size);
    auto directory = std::filesystem::path(path).parent_path().u8string();
    ggml_backend_load_all_from_path(reinterpret_cast<const char *>(directory.c_str()));
#endif
    llama_backend_init();
#ifdef _WIN32
    if (std::string(weights) == "--check") {
        const bool available = ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_CPU) != nullptr;
        llama_backend_free();
        return available ? 0 : 3;
    }
#endif
    auto mp = llama_model_default_params();
    mp.n_gpu_layers = 0;
    ggml_backend_dev_t cpuOnly[] = {nullptr};
    mp.devices = cpuOnly;
    auto model = llama_model_load_from_file(weights, mp);
    if (!model) return 3;
    const auto dimensions = llama_model_n_embd_out(model);
    if (dimensions != 640 && dimensions != 1024) return 3;
    auto vocab = llama_model_get_vocab(model);
    auto cp = llama_context_default_params();
    cp.n_ctx = cp.n_batch = cp.n_ubatch = 1024;
    cp.n_threads = cp.n_threads_batch = 2;
    cp.embeddings = true;
    cp.pooling_type = LLAMA_POOLING_TYPE_LAST;
    cp.attention_type = LLAMA_ATTENTION_TYPE_CAUSAL;
    cp.offload_kqv = cp.op_offload = false;
    auto ctx = llama_init_from_model(model, cp);
    if (!ctx || !vocab) return 4;
    auto batch = llama_batch_ext_init(ctx);
    if (!batch) return 4;
    std::string text;
    while (std::getline(input, text)) {
        if (text.size() > 32768) return 5;
        if (query) text.insert(0, "Instruct: Retrieve movies that match the plot, cast or characters described by the viewer.\nQuery: ");
        std::vector<llama_token> tokens(text.size() + 8);
        int n = llama_tokenize(vocab, text.data(), text.size(), tokens.data(), tokens.size(), true, false);
        if (n <= 0) return 6;
        auto eos = llama_vocab_eos(vocab);
        if (eos < 0) return 6;
        if (tokens[n-1] != eos) tokens[n++] = eos;
        std::vector<float> vector(dimensions);
        if (n <= 1024) {
            if (auto memory = llama_get_memory(ctx)) llama_memory_clear(memory, false);
            llama_batch_ext_clear(batch);
            for (int i = 0; i < n; ++i) {
                auto k = llama_batch_ext_add_token(batch, 0, tokens[i]);
                llama_pos pos = i;
                if (k < 0 || !llama_batch_ext_set_pos(batch, k, &pos)
                    || !llama_batch_ext_set_output_logits(batch, k, i + 1 == n)) return 7;
            }
            if (llama_process(ctx, LLAMA_PROCESS_TYPE_DECODE, batch) != 0) return 7;
            auto p = llama_get_embeddings_seq(ctx, 0);
            if (!p) return 8;
            double sum = 0;
            for (size_t j = 0; j < vector.size(); ++j) sum += double(p[j]) * p[j];
            if (!(sum > 0) || !std::isfinite(sum)) return 8;
            const auto norm = std::sqrt(sum);
            for (size_t j = 0; j < vector.size(); ++j) vector[j] = float(p[j] / norm);
        }
        output.write(reinterpret_cast<const char *>(vector.data()), vector.size() * sizeof(float));
        if (!output) return 9;
    }
    llama_batch_ext_free(batch);
    llama_free(ctx);
    llama_model_free(model);
    llama_backend_free();
    return 0;
}

#ifdef _WIN32
int wmain(int argc, wchar_t **argv) {
    if (argc != 2 && !(argc == 3 && std::wstring(argv[2]) == L"--query")) return 2;
    // A translated line feed in a float would corrupt every subsequent frame.
    if (_setmode(_fileno(stdout), _O_BINARY) == -1) return 9;
    auto path = std::filesystem::path(argv[1]).u8string();
    return encode(reinterpret_cast<const char *>(path.c_str()), argc == 3, std::cin, std::cout);
}
#else
int main(int argc, char **argv) {
    if (argc != 2 && !(argc == 3 && std::string(argv[2]) == "--query")) return 2;
    return encode(argv[1], argc == 3, std::cin, std::cout);
}
#endif

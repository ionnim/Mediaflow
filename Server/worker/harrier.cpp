// Build against the client-pinned llama.cpp b12939. Input: one UTF-8 document per line.
// Output: 640 (270M) or 1024 (0.6B) IEEE754 little-endian floats per document.
#include <llama.h>
#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <iostream>
#include <string>
#include <vector>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <fcntl.h>
#include <io.h>
#include <filesystem>
#endif

// --index is a persistent, framed pipe. Preserve the old one-shot and query
// protocols for standalone installations and for the model verification step.
static int encode(const char *weights, bool query, std::istream &input, std::ostream &output,
                  std::string mode = "", int threads = 2) {
    const bool stream = !mode.empty();
    if (threads < 1 || threads > 32 ||
        (stream && mode != "cpu" && mode != "cuda" && mode != "vulkan" && mode != "discrete")) return 2;
    const bool gpu = stream && mode != "cpu";
    static int offloaded = 0;
    static_assert(std::endian::native == std::endian::little && sizeof(float) == 4);
    llama_log_set([](ggml_log_level, const char *line, void *data) {
        // Only report layers confirmed by the pinned loader, never echo prompts or paths.
        auto count = std::strstr(line, "offloaded ");
        int layers;
        if (count && std::sscanf(count, "offloaded %d/", &layers) == 1) *static_cast<int *>(data) = layers;
    }, &offloaded);
#ifdef _WIN32
    std::wstring path(32768, L'\0');
    const auto size = GetModuleFileNameW(nullptr, path.data(), DWORD(path.size()));
    if (!size || size >= path.size()) return 3;
    path.resize(size);
    const auto dir = std::filesystem::path(path).parent_path();
    // Only the CPU libraries use the auto-discovery naming convention. A bad
    // display driver must not prevent a separate CPU process from starting.
    _wputenv_s(L"GGML_BACKEND_PATH", L"");
    const auto directory = dir.u8string();
    ggml_backend_load_all_from_path(reinterpret_cast<const char *>(directory.c_str()));
    if (gpu) {
        auto dll = dir / L"mediaflow-vulkan.dll";
        if (mode == "cuda") {
            std::wstring cuda(32768, L'\0');
            DWORD n = GetEnvironmentVariableW(L"MEDIAFLOW_CUDA_PATH", cuda.data(), DWORD(cuda.size()));
            if (!n || n >= cuda.size()) return 10;
            cuda.resize(n);
            if (!std::filesystem::path(cuda).is_absolute() || !SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_DEFAULT_DIRS)
                || !AddDllDirectory(cuda.c_str())) return 10;
            dll = std::filesystem::path(cuda) / L"ggml-cuda.dll";
        }
        const auto backend = dll.u8string();
        if (!ggml_backend_load(reinterpret_cast<const char *>(backend.c_str()))) return 10;
    }
#else
    if (gpu) return 10;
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
    ggml_backend_dev_t devices[] = {nullptr, nullptr};
    if (gpu) {
        int best = -1;
        for (size_t i = 0; i < ggml_backend_dev_count(); i++) {
            auto device = ggml_backend_dev_get(i);
            const auto type = ggml_backend_dev_type(device);
            if (type != GGML_BACKEND_DEVICE_TYPE_GPU &&
                !(mode == "vulkan" && type == GGML_BACKEND_DEVICE_TYPE_IGPU)) continue;
            const std::string name = ggml_backend_dev_name(device);
            if (!name.starts_with(mode == "cuda" ? "CUDA" : "Vulkan")) continue;
            const std::string description = ggml_backend_dev_description(device);
            int rank = (type == GGML_BACKEND_DEVICE_TYPE_GPU ? 4 : 0)
                + (description.find("NVIDIA") != std::string::npos ? 1 : 0);
            if (rank > best) { devices[0] = device; best = rank; }
        }
        if (!devices[0]) return 10;
    }
    mp.n_gpu_layers = gpu ? -1 : 0;
    mp.split_mode = LLAMA_SPLIT_MODE_NONE;
    mp.devices = devices;
    auto model = llama_model_load_from_file(weights, mp);
    if (!model) return 3;
    if (gpu && offloaded <= 0) return 10;
    const auto dimensions = llama_model_n_embd_out(model);
    if (dimensions != 640 && dimensions != 1024) return 3;
    auto vocab = llama_model_get_vocab(model);
    auto cp = llama_context_default_params();
    cp.n_ctx = cp.n_batch = cp.n_ubatch = 1024;
    cp.n_threads = cp.n_threads_batch = threads;
    cp.embeddings = true;
    cp.pooling_type = LLAMA_POOLING_TYPE_LAST;
    cp.attention_type = LLAMA_ATTENTION_TYPE_CAUSAL;
    cp.offload_kqv = cp.op_offload = gpu;
    auto ctx = llama_init_from_model(model, cp);
    if (!ctx || !vocab) return 4;
    auto batch = llama_batch_ext_init(ctx);
    if (!batch) return 4;
    if (stream) {
        std::string device = gpu ? ggml_backend_dev_description(devices[0]) : "CPU";
        for (char &c : device) if (static_cast<unsigned char>(c) < 32) c = ' ';
        output << "MF1\t" << (gpu ? (mode == "cuda" ? "CUDA" : "Vulkan") : "CPU")
               << '\t' << threads << '\t' << offloaded << '\t' << device << '\n' << std::flush;
    }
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
        if (stream) output.flush();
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
    const bool stream = argc == 5 && std::wstring(argv[2]) == L"--index";
    if (!stream && argc != 2 && !(argc == 3 && std::wstring(argv[2]) == L"--query")) return 2;
    // A translated line feed in a float would corrupt every subsequent frame.
    if (_setmode(_fileno(stdout), _O_BINARY) == -1) return 9;
    auto path = std::filesystem::path(argv[1]).u8string();
    const std::wstring mode = stream ? argv[3] : L"";
    return encode(reinterpret_cast<const char *>(path.c_str()), argc == 3, std::cin, std::cout,
                  std::string(mode.begin(), mode.end()), stream ? _wtoi(argv[4]) : 2);
}
#else
int main(int argc, char **argv) {
    if (argc == 5 && std::string(argv[2]) == "--index")
        return encode(argv[1], false, std::cin, std::cout, argv[3], std::atoi(argv[4]));
    if (argc != 2 && !(argc == 3 && std::string(argv[2]) == "--query")) return 2;
    return encode(argv[1], argc == 3, std::cin, std::cout);
}
#endif

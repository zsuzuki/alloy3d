// Standalone predictions and untimed field export are independent of Metal draw measurements.
#include "fields.h"
#include <iostream>
#include <thread>
#include <sys/resource.h>
using namespace shop;

// Total user and kernel CPU time across all threads of this process.
// Unlike elapsed prediction time, this can exceed one millisecond per millisecond.
double cpuMs()
{
  rusage r{};
  require(getrusage(RUSAGE_SELF, &r) == 0, "process CPU time unavailable");
  return (r.ru_utime.tv_sec + r.ru_stime.tv_sec) * 1000. +
         (r.ru_utime.tv_usec + r.ru_stime.tv_usec) * .001;
}

void tables(const Path &root)
{
  std::ifstream src(root / "reference.f32", std::ios::binary);
  src.exceptions(std::ios::failbit | std::ios::badbit);
  for (auto name : {"reference.bin", "dense.bin", "keys.bin"})
    require(!std::filesystem::exists(root / name), "tables already exist");
  std::ofstream all(root / "reference.bin", std::ios::binary),
      dense(root / "dense.bin", std::ios::binary), keys(root / "keys.bin", std::ios::binary);
  std::vector<float> row(count * 6);
  Pack               pack;
  Bytes              v;
  for (unsigned i = 0; i <= last; ++i)
  {
    src.read(reinterpret_cast<char *>(row.data()), row.size() * sizeof(float));
    pack.encode(row.data(), 6, 1, v);
    write(all, v);
    if (!(i % 2))
      write(dense, v);
    if (!(i % 16))
      write(keys, v);
  }
}

void run(const Path &root, const std::string &mode, const std::string &action, const Path &out)
{
  require(std::filesystem::create_directory(out), "choose a new output directory");
  auto   start = Clock::now();
  Field  f(root, mode);
  double load = ms(start);
  Bytes  v;
  if (action == "export")
  {
    std::ofstream data(out / "packed.bin", std::ios::binary), results;
    if (f.decoder)
      results.open(out / "raw.f16", std::ios::binary);
    for (unsigned i = 0; i <= last; ++i)
    {
      float phase = float(i) / last;
      if (f.decoder)
        f.decoder->predict(phase, v, &results);
      else
        f.evaluate(phase, v);
      require(v.size() == fieldBytes, "empty field");
      write(data, v);
    }
    require(!f.decoder || bool(results), "cannot save raw predictions");
    return;
  }
  bool trace = action == "trace";
  require(trace || action == "bench", "expected export, trace or bench");
  int               n = trace ? 160 : 540;
  std::vector<Cost> times;
  times.reserve(n);
  double cpuStart = 0;
  for (int i = 0; i < n; ++i)
  {
    if (i == 40)
      cpuStart = cpuMs();
    times.push_back(f.evaluate(float(i % 129) / last, v));
    if (trace)
      std::this_thread::sleep_for(std::chrono::milliseconds(10));
  }
  if (!trace)
  {
    double        cpu = cpuMs() - cpuStart;
    std::ofstream usage(out / "usage.csv");
    usage << "count,cpu_ms,load_ms,first_ms\n"
          << n - 40 << ',' << cpu << ',' << load << ',' << times[0].prediction + times[0].pack
          << '\n';
    require(usage.good(), "cannot save CPU time");
  }
  std::ofstream log(out / "times.csv");
  log << "index,predict_ms,pack_ms\n";
  for (int i = 0; i < n; ++i)
    log << i << ',' << times[i].prediction << ',' << times[i].pack << '\n';
  require(log.good(), "cannot save times");
  double sum = 0;
  for (int i = 40; i < n; ++i)
    sum += times[i].prediction + times[i].pack;
  std::cout << mode << " init " << load << " ms, first " << times[0].prediction + times[0].pack
            << " ms, warm mean " << sum / (n - 40) << " ms\n";
}

int main(int argc, char **argv)
{
  @autoreleasepool
  {
    try
    {
      if (argc == 3 && std::string(argv[2]) == "tables")
        tables(argv[1]);
      else if (argc == 5)
        run(argv[1], argv[2], argv[3], argv[4]);
      else
        return 2;
    }
    catch (const std::exception &e)
    {
      std::cerr << e.what() << '\n';
      return 1;
    }
  }
}

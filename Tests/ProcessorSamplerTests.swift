import Foundation

func runProcessorSamplerTests() {
    let lines = """
       PID PPID %CPU COMM
       123 1 310.0 ps
       649 1 129.5 com.eset.network
       450 1  33.3 WindowServer
       490 1  27.1 trustd
       432 1   nan broken
       987 1  -2.0 broken
      1451 1  10.1 Codex (Aperitif Renderer)
        16 1   9.0 Мой процесс
       888 1   0.1 other
    """
    let rows = ProcessorSampler.parse(lines, excluding: 123)
    precondition(rows.map(\.pid) == [649, 450, 490, 1451, 16, 888])
    precondition(rows[0] == ProcessorLoad(pid: 649, name: "com.eset.network", percent: 129.5, parent: 1))
    precondition(rows[3].name == "Codex (Aperitif Renderer)" && rows[4].name == "Мой процесс")
    let services = ProcessorSampler.group(rows, apps: [])
    precondition(services == rows && services.allSatisfy { $0.target == nil })
    let base: ProcessorSampler.Ticks = (user: 10, system: 12, idle: 42, nice: 0)
    precondition(ProcessorSampler.usage(from: base, to: base) == nil)
    precondition(ProcessorSampler.usage(from: base, to: (10, 12, 72, 0)) == 0)
    precondition(ProcessorSampler.usage(from: base, to: (21, 20, 122, 1)) == 20)
    precondition(ProcessorSampler.usage(from: (.max, 0, 0, 0), to: (0, 0, 1, 0)) == 50)
}

#!/usr/bin/env bash
# Build-time CPU frequency cap, applied in the kernel's built-in cpufreq core.
#
# Why the core: on marble the cpufreq driver (qcom-cpufreq-hw) is a loadable module
# that ships with the ROM, so patching its source changes nothing. Every driver goes
# through cpufreq_table_validate_and_sort() in drivers/cpufreq/freq_table.c, which
# is built into the kernel image.
#
# What it does, per capped cluster, right after the driver has built its table:
#   * table rows above the cap are marked CPUFREQ_ENTRY_INVALID (row indexes are kept,
#     the driver writes the row index to the hardware);
#   * the matching OPPs are disabled, so the Energy Model (registered later by the core
#     from the enabled OPPs), the LMH thermal logic (dev_pm_opp_find_freq_floor) and the
#     arch_topology capacity code (CPUFREQ_CREATE_POLICY, which reads
#     cpuinfo.max_freq) all see the same shorter table;
#   * a cap below every step of the cluster is ignored with a warning.
# Order in cpufreq_online(): driver init -> THIS -> CREATE_POLICY notifier ->
# register_em -> governor start.
#
# Inputs (env, kHz; empty = leave that cluster untouched):
#   BIG_MAX_KHZ, PRIME_MAX_KHZ, BIG_CPU (default 4), PRIME_CPU (default 7)
# With both caps empty this script does nothing.
set -euo pipefail

KERNEL_DIR="${KERNEL_DIR:-kernel-source}"
BIG_MAX_KHZ="${BIG_MAX_KHZ:-}"
PRIME_MAX_KHZ="${PRIME_MAX_KHZ:-}"
BIG_CPU="${BIG_CPU:-4}"
PRIME_CPU="${PRIME_CPU:-7}"

if [[ -z "${BIG_MAX_KHZ}" && -z "${PRIME_MAX_KHZ}" ]]; then
    echo "No CPU frequency cap requested; leaving cpufreq core untouched."
    exit 0
fi

# Lowest real step of each cluster (from the device's scaling_available_frequencies).
BIG_MIN_KHZ="${BIG_MIN_KHZ:-633600}"
PRIME_MIN_KHZ="${PRIME_MIN_KHZ:-787200}"

check() {  # name value min
    local name="$1" value="$2" min="$3"
    [[ -z "${value}" ]] && return 0
    if ! [[ "${value}" =~ ^[0-9]+$ ]]; then
        echo "::error::${name}='${value}' is not a number (use kHz, e.g. 2227200)"; exit 1
    fi
    if (( value < 100000 )); then
        echo "::error::${name}=${value} looks like MHz; use kHz (e.g. 2227200)"; exit 1
    fi
    if (( value < min )); then
        echo "::error::${name}=${value} is below the cluster's lowest step (${min} kHz)"; exit 1
    fi
}
check BIG_MAX_KHZ "${BIG_MAX_KHZ}" "${BIG_MIN_KHZ}"
check PRIME_MAX_KHZ "${PRIME_MAX_KHZ}" "${PRIME_MIN_KHZ}"

SRC="${KERNEL_DIR}/drivers/cpufreq/freq_table.c"
[[ -f "${SRC}" ]] || { echo "::error::${SRC} not found"; exit 1; }

SRC="${SRC}" BIG_MAX_KHZ="${BIG_MAX_KHZ:-0}" PRIME_MAX_KHZ="${PRIME_MAX_KHZ:-0}" \
BIG_CPU="${BIG_CPU}" PRIME_CPU="${PRIME_CPU}" python3 - <<'PY'
import os, sys, pathlib

p = pathlib.Path(os.environ["SRC"])
t = p.read_text()

if "QCOM_CPUFREQ_CAP" in t:
    print("cpufreq cap already applied; nothing to do")
    sys.exit(0)

def sub(old, new):
    global t
    n = t.count(old)
    if n != 1:
        print(f"::error::cpufreq cap: anchor found {n} times (need exactly 1):\n{old}")
        sys.exit(1)
    t = t.replace(old, new, 1)

big, prime = os.environ["BIG_MAX_KHZ"], os.environ["PRIME_MAX_KHZ"]
bigcpu, primecpu = os.environ["BIG_CPU"], os.environ["PRIME_CPU"]

sub('''#include <trace/hooks/cpufreq.h>
''', '''#include <trace/hooks/cpufreq.h>
#include <linux/cpu.h>
#include <linux/cpumask.h>
#include <linux/pm_opp.h>
''')

sub('''int cpufreq_table_validate_and_sort(struct cpufreq_policy *policy)
{''', f'''/* QCOM_CPUFREQ_CAP: build-time per-cluster maximum frequency (kHz), 0 = none */
#define QCOM_CPUFREQ_CAP_BIG_CPU\t{bigcpu}
#define QCOM_CPUFREQ_CAP_PRIME_CPU\t{primecpu}
#define QCOM_CPUFREQ_CAP_BIG_KHZ\t{big}U
#define QCOM_CPUFREQ_CAP_PRIME_KHZ\t{prime}U

static unsigned int qcom_cpufreq_cap_khz(struct cpufreq_policy *policy)
{{
\tif (cpumask_test_cpu(QCOM_CPUFREQ_CAP_PRIME_CPU, policy->cpus))
\t\treturn QCOM_CPUFREQ_CAP_PRIME_KHZ;
\tif (cpumask_test_cpu(QCOM_CPUFREQ_CAP_BIG_CPU, policy->cpus))
\t\treturn QCOM_CPUFREQ_CAP_BIG_KHZ;
\treturn 0;
}}

static void qcom_cpufreq_apply_cap(struct cpufreq_policy *policy)
{{
\tstruct cpufreq_frequency_table *pos, *table = policy->freq_table;
\tunsigned int cap = qcom_cpufreq_cap_khz(policy);
\tunsigned int usable = 0;
\tstruct device *cpu_dev;

\tif (!cap)
\t\treturn;

\t/* Never leave a policy without a usable step. */
\tcpufreq_for_each_valid_entry(pos, table)
\t\tif (pos->frequency <= cap)
\t\t\tusable++;
\tif (!usable) {{
\t\tpr_warn("cpufreq: cap %u kHz is below every step of CPU%u, ignored\\n",
\t\t\tcap, policy->cpu);
\t\treturn;
\t}}

\tcpu_dev = get_cpu_device(policy->cpu);

\tcpufreq_for_each_valid_entry(pos, table) {{
\t\tif (pos->frequency <= cap)
\t\t\tcontinue;
\t\tif (cpu_dev)
\t\t\tdev_pm_opp_disable(cpu_dev, (unsigned long)pos->frequency * 1000UL);
\t\tpos->frequency = CPUFREQ_ENTRY_INVALID;
\t}}

\t/* A driver-preset cpuinfo.max_freq above the cap would survive the cpuinfo pass. */
\tif (policy->cpuinfo.max_freq > cap)
\t\tpolicy->cpuinfo.max_freq = cap;

\tpr_info("cpufreq: policy CPU%u capped at %u kHz\\n", policy->cpu, cap);
}}

int cpufreq_table_validate_and_sort(struct cpufreq_policy *policy)
{{''')

sub('''\tret = cpufreq_frequency_table_cpuinfo(policy, policy->freq_table);
\tif (ret)
\t\treturn ret;

\treturn set_freq_table_sorted(policy);''',
'''\tqcom_cpufreq_apply_cap(policy);

\tret = cpufreq_frequency_table_cpuinfo(policy, policy->freq_table);
\tif (ret)
\t\treturn ret;

\treturn set_freq_table_sorted(policy);''')

p.write_text(t)
print("cpufreq cap applied")
PY
echo "cpufreq cap: big=${BIG_MAX_KHZ:-none} kHz (cpu${BIG_CPU}), prime=${PRIME_MAX_KHZ:-none} kHz (cpu${PRIME_CPU})"

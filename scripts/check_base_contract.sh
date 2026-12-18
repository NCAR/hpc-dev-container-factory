#!/bin/bash
#-------------------------------------------------------------------------------
# check_base_contract.sh [--published]
#
# Checks that this image keeps the promises CONTRACT.md makes to anything built
# on it, and a few things the factory itself promises about its images.  Runs
# inside the image:
#
#     docker run --rm <image> /container/extras/check_base_contract.sh
#     apptainer exec <image>.sif /container/extras/check_base_contract.sh
#
# --published   also require what only the publish stage adds (OSU and its app
#               contract).  Without it, their absence is a SKIP.
#
# --record      write the ELF files this image installed, the ones check 9
#               scans, to /container/extras/base-elf.list, and exit.  The
#               factory runs it last in each stage that installs files, so an
#               image built on this one is checked against the base's files
#               only: its own layer may target a CPU by design.
#
# EXPECT_CONDA=true|false, if set, checks that Miniforge is present or absent.
# EXPECT_GPU=cuda|nogpu, if set, checks that the CUDA runtime is present or absent.
#
# Prints one line per check, PASS / FAIL / SKIP / INFO, and exits non-zero if
# anything FAILed.
#-------------------------------------------------------------------------------
published=0 record=0
case "${1:-}" in
    --published) published=1 ;;
    --record)    record=1 ;;
esac
base_elf_list=/container/extras/base-elf.list

# The ELF files check 9 holds to the portable target, one per line.  Not
# scanned: the compilers, CUDA/ROCm and Miniforge, which are not ours; OpenBLAS
# and FFTW, which dispatch (check 8 covers FFTW's MPI part); and libmpi, which
# under both MPIs builds one AVX-512 file and checks the CPU before calling it
# (Open MPI's op/avx, MPICH's MPL_Memcpy_stream_avx512f).  Its symbols are
# stripped, so report_cpu_features cannot tell that code from an unguarded build.
portable_elf_files () {
    find /container -xdev \
         \( -path /container/nvhpc -o -path /container/intel-oneapi -o -path /container/aocc \
            -o -path /container/llvm -o -path /container/gcc -o -path /container/cuda \
            -o -path /container/rocm -o -path /container/miniforge \
            -o -path /container/openblas -o -path /container/fftw \) -prune \
         -o -type f \( -name '*.so*' -o -perm -u+x \) -print0 \
    | while IFS= read -r -d '' f; do
          [ "$(head -c 4 "${f}" 2>/dev/null)" = $'\x7fELF' ] || continue
          case "${f##*/}" in libmpi.so*) continue ;; esac
          printf '%s\n' "${f}"
      done
}

if [ "${record}" = 1 ]; then
    portable_elf_files | sort > "${base_elf_list}" || exit 1
    echo "recorded $(wc -l < "${base_elf_list}") ELF files in ${base_elf_list}"
    exit 0
fi

[ -r /container/config_env.sh ] && source /container/config_env.sh

nfail=0
pass () { printf 'PASS  %s\n' "$*"; }
fail () { printf 'FAIL  %s\n' "$*"; nfail=$((nfail + 1)); }
skip () { printf 'SKIP  %s\n' "$*"; }
info () { printf 'INFO  %s\n' "$*"; }

work="$(mktemp -d "${TMPDIR:-/tmp}/contract.XXXXXX")" || { echo "cannot make a work directory"; exit 1; }
trap 'rm -rf "${work}"' EXIT
arch="$(uname -m)"

echo "== the base contract (CONTRACT.md) =="

# 1. config_env.sh
if [ -r /container/config_env.sh ]; then
    pass "/container/config_env.sh is present"
else
    fail "/container/config_env.sh is missing"
fi

# 2. build_common.cfg sets INSTALL_ROOT and STAGE_DIR
if [ -r /container/extras/build_common.cfg ]; then
    vals="$(unset INSTALL_ROOT STAGE_DIR; source /container/extras/build_common.cfg >/dev/null 2>&1
            echo "${INSTALL_ROOT:-}|${STAGE_DIR:-}")"
    if [ -n "${vals%%|*}" ] && [ -n "${vals##*|}" ]; then
        pass "build_common.cfg sets INSTALL_ROOT=${vals%%|*} STAGE_DIR=${vals##*|}"
    else
        fail "build_common.cfg does not set INSTALL_ROOT and STAGE_DIR (got '${vals}')"
    fi
else
    fail "/container/extras/build_common.cfg is missing"
fi

# 3. MARCH_FLAGS is declared, even when empty
if grep -q '^export MARCH_FLAGS=' /container/config_env.sh 2>/dev/null; then
    pass "MARCH_FLAGS is declared (\"${MARCH_FLAGS:-}\")"
else
    fail "MARCH_FLAGS is not exported by config_env.sh"
fi

# 4. CC, CXX, FC, and the MPI wrappers
for v in CC CXX FC; do
    val="${!v:-}"
    if [ -n "${val}" ] && command -v "${val%% *}" >/dev/null 2>&1; then
        pass "${v}=${val}"
    else
        fail "${v} is unset or not runnable ('${val}')"
    fi
done
for w in mpicc mpicxx mpifort; do
    if command -v "${w}" >/dev/null 2>&1; then
        pass "${w} -> $(command -v "${w}")"
    else
        fail "${w} is not on PATH"
    fi
done

# 5. report_placement and report_cpu_features
if [ -x /container/bin/report_placement ]; then
    pass "/container/bin/report_placement is installed"
else
    fail "/container/bin/report_placement is missing"
fi
if [ -x /container/bin/report_cpu_features ]; then
    probe="/container/bin/report_placement"
    [ -x "${probe}" ] || probe="$(command -v bash)"
    /container/bin/report_cpu_features "${probe}" > "${work}/rcf.txt" 2>&1
    case "${arch}" in
        x86_64)  want='AVX-512 required: ' ;;
        aarch64) want='SVE required: ' ;;
        *)       want='== host' ;;
    esac
    if grep -q "${want}" "${work}/rcf.txt"; then
        pass "report_cpu_features reports '$(grep -m1 "${want}" "${work}/rcf.txt" | sed 's/^ *//')' for ${probe##*/}"
    else
        fail "report_cpu_features printed no '${want}' line for ${probe}"
        sed 's/^/      /' "${work}/rcf.txt"
    fi
else
    fail "/container/bin/report_cpu_features is missing"
fi

# 6. OSU and its app contract -- added by the publish stage
osu=/container/app.d/osu
if [ -f "${osu}/app.yaml" ] && [ -x "${osu}/launch" ] && [ -x "${osu}/extract" ]; then
    if grep -q '@OMB_VERSION@' "${osu}/app.yaml"; then
        fail "${osu}/app.yaml still has @OMB_VERSION@ in it"
    else
        bin="$(sed -n 's/^binary: *//p' "${osu}/app.yaml")"
        if [ -x "${bin}" ]; then
            pass "OSU app contract at ${osu}, binary ${bin##*/} present"
        else
            fail "OSU app contract names a binary that is not there: ${bin}"
        fi
        # extract names a figure for its column, so a bandwidth is not
        # recorded, and ranked, as a latency.
        mkdir -p "${work}/osu"
        printf '%s\n' '# OSU MPI-CUDA Bandwidth Test v7.5' '# Size      Bandwidth (MB/s)' \
            '8                       0.96' '4194304             88038.47' > "${work}/osu/app.out"
        got="$("${osu}/extract" "${work}/osu" | tr '\n' ' ')"
        want='msg_bytes=4194304 bandwidth_mbps=88038.47 small_msg_bytes=8 bandwidth_mbps_small=0.96 benchmark=Bandwidth '
        if [ "${got}" = "${want}" ]; then
            pass "OSU extract names a bandwidth table's figure bandwidth_mbps"
        else
            fail "OSU extract on a bandwidth table: got '${got}', want '${want}'"
        fi
    fi
elif [ "${published}" = 1 ]; then
    fail "no OSU app contract at ${osu} (app.yaml, launch, extract)"
else
    skip "OSU app contract: installed by the publish stage (use --published on a published image)"
fi

# 7. OpenBLAS, DYNAMIC_ARCH
if [ -n "${OPENBLAS_ROOT:-}" ] && [ -d "${OPENBLAS_ROOT}" ]; then
    cat > "${work}/blas.c" <<'EOF'
#include <stdio.h>
#include <cblas.h>
int main(void)
{
    double a[4] = {1, 2, 3, 4}, b[4] = {5, 6, 7, 8}, c[4] = {0, 0, 0, 0};
    cblas_dgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, 2, 2, 2, 1.0, a, 2, b, 2, 0.0, c, 2);
    printf("%s|%s\n", openblas_get_corename(), openblas_get_config());
    return !(c[0] == 19 && c[1] == 22 && c[2] == 43 && c[3] == 50);
}
EOF
    if ${CC:-cc} -o "${work}/blas" "${work}/blas.c" -I"${OPENBLAS_ROOT}/include" \
           -L"${OPENBLAS_ROOT}/lib" -Wl,-rpath,"${OPENBLAS_ROOT}/lib" -lopenblas > "${work}/blas.log" 2>&1; then
        if out="$("${work}/blas" 2>&1)"; then
            core="${out%%|*}" cfg="${out#*|}"
            case "${cfg}" in
                *DYNAMIC_ARCH*) pass "OpenBLAS ${OPENBLAS_VERSION:-?}: DGEMM correct, DYNAMIC_ARCH, picked '${core}' on this host" ;;
                *)              fail "OpenBLAS is not a DYNAMIC_ARCH build (config: ${cfg})" ;;
            esac
        else
            fail "OpenBLAS DGEMM gave the wrong answer, or the probe crashed: ${out}"
        fi
    else
        fail "cannot compile and link against OpenBLAS with CC=${CC:-cc}"
        sed 's/^/      /' "${work}/blas.log" | tail -n 20
    fi
else
    fail "OPENBLAS_ROOT is unset or missing ('${OPENBLAS_ROOT:-}')"
fi

# 8. FFTW with its SIMD codelets
case "${arch}" in
    x86_64)  codelets="avx avx2 avx512" ;;
    aarch64) codelets="neon" ;;
    *)       codelets="" ;;
esac
if [ -n "${FFTW_ROOT:-}" ] && [ -d "${FFTW_ROOT}" ]; then
    for prec in "" f; do
        lib="$(ls -d "${FFTW_ROOT}"/lib*/libfftw3${prec}.so 2>/dev/null | head -1)"
        lib="$(readlink -f "${lib}" 2>/dev/null)"
        if [ ! -f "${lib}" ]; then
            fail "no libfftw3${prec}.so under ${FFTW_ROOT}"
            continue
        fi
        missing=""
        for c in ${codelets}; do
            grep -aqE "n1fv_[0-9]+_${c}(\b|_)" "${lib}" || missing="${missing} ${c}"
        done
        if [ -z "${missing}" ]; then
            pass "libfftw3${prec}: SIMD codelets present (${codelets:-none expected on ${arch}})"
        else
            fail "libfftw3${prec}: no${missing} codelets -- configured without its SIMD flags?"
        fi
    done
    # The MPI libraries have no SIMD codelets, so any wide instruction in them
    # means the compiler targeted the build runner's CPU (nvc does, without
    # -tp).  It shows only when that runner had the ISA; the gcc-built serial
    # libraries are not checked this way, as their dispatched codelets are
    # stripped of the names that would set them apart.
    for prec in "" f; do
        mlib="$(readlink -f "$(ls -d "${FFTW_ROOT}"/lib*/libfftw3${prec}_mpi.so 2>/dev/null | head -1)" 2>/dev/null)"
        if [ ! -f "${mlib}" ]; then
            fail "no libfftw3${prec}_mpi.so under ${FFTW_ROOT}"
        elif [ -x /container/bin/report_cpu_features ] \
             && /container/bin/report_cpu_features "${mlib}" 2>/dev/null | grep -q ' required: YES'; then
            fail "libfftw3${prec}_mpi needs $(/container/bin/report_cpu_features "${mlib}" | sed -n 's/^ *\(.*\) required: YES.*/\1/p') -- built for the build runner's CPU, not portably"
        else
            pass "libfftw3${prec}_mpi: no instructions beyond the portable target"
        fi
    done
    cat > "${work}/fft.c" <<'EOF'
#include <stdio.h>
#include <fftw3.h>
int main(void)
{
    int n = 1024;
    fftw_complex *in = fftw_malloc(sizeof(fftw_complex) * n), *out = fftw_malloc(sizeof(fftw_complex) * n);
    fftw_plan p = fftw_plan_dft_1d(n, in, out, FFTW_FORWARD, FFTW_MEASURE);
    fftw_print_plan(p);
    printf("\n");
    fftw_destroy_plan(p); fftw_free(in); fftw_free(out);
    return 0;
}
EOF
    if ${CC:-cc} -o "${work}/fft" "${work}/fft.c" -I"${FFTW_ROOT}/include" -L"$(dirname "${lib}")" \
           -Wl,-rpath,"$(dirname "${lib}")" -lfftw3 -lm > "${work}/fft.log" 2>&1 \
       && "${work}/fft" > "${work}/plan.txt" 2>&1; then
        chose="$(grep -oE '_(sse2|avx2?|avx512|neon)(_128)?' "${work}/plan.txt" | sort | uniq -c | tr -s ' ' | tr '\n' ',' | sed 's/,$//')"
        info "FFTW planner, n=1024 on this host, chose codelets:${chose:- scalar only}"
    else
        info "could not run an FFTW plan probe (see below)"
        sed 's/^/      /' "${work}/fft.log" | tail -n 10
    fi
else
    fail "FFTW_ROOT is unset or missing ('${FFTW_ROOT:-}')"
fi

# 9. Portable: nothing the base built needs more than its architecture's
#    baseline (or nvhpc's -tp).  A compile that loses its flags targets the
#    build runner's CPU under nvc, and the image then dies with SIGILL elsewhere
#    -- as Open MPI 5.0.10's PRRTE did (issue #5).  Scans the files --record
#    listed, so a layer built on top, which may target a CPU on purpose, is not
#    held to it; see portable_elf_files for what is left out.
if [ -x /container/bin/report_cpu_features ]; then
    if [ -r "${base_elf_list}" ]; then
        scope="the base's, from ${base_elf_list}"
        cat "${base_elf_list}" > "${work}/elf.txt"
    else
        scope="every layer under /container: no ${base_elf_list}"
        portable_elf_files > "${work}/elf.txt"
    fi
    nscan=0 ngone=0
    : > "${work}/wide.txt"
    while IFS= read -r f; do
        [ -f "${f}" ] || { ngone=$((ngone + 1)); continue; }
        nscan=$((nscan + 1))
        wide="$(/container/bin/report_cpu_features "${f}" 2>/dev/null | sed -n 's/^ *\(.*\) required: YES.*/\1/p')"
        [ -n "${wide}" ] && echo "${f} needs ${wide}" >> "${work}/wide.txt"
    done < "${work}/elf.txt"
    if [ -s "${work}/wide.txt" ]; then
        fail "$(wc -l < "${work}/wide.txt") of ${nscan} ELF files (${scope}) need more than the portable target -- built for the build runner's CPU:"
        sed 's/^/      /' "${work}/wide.txt"
    else
        pass "${nscan} ELF files (${scope}) need no more than the portable target"
    fi
    [ "${ngone}" -gt 0 ] && info "${ngone} file(s) in ${base_elf_list} are no longer in the image"
else
    skip "portability scan: /container/bin/report_cpu_features is missing (check 5)"
fi

# 10. HeFFTe is on the dynamic linker's path, as section 4 promises of every
#     library.  Its CMake install puts it in lib64/ on some distributions and
#     lib/ on others, and heffte.conf once named the wrong one.
if [ -n "${HEFFTE_ROOT:-}" ]; then
    hlib="$(ldconfig -p 2>/dev/null | sed -n 's/^.*libheffte\.so[^ ]* .*=> //p' | head -1)"
    case "${hlib}" in
        "${HEFFTE_ROOT}"/*) pass "libheffte resolves through the linker cache: ${hlib}" ;;
        "")                 fail "libheffte is not in the linker cache (HEFFTE_ROOT=${HEFFTE_ROOT})" ;;
        *)                  fail "libheffte resolves to ${hlib}, not under HEFFTE_ROOT=${HEFFTE_ROOT}" ;;
    esac
else
    fail "HEFFTE_ROOT is unset"
fi

# 11. GPU images (section 5).  EXPECT_GPU=cuda|nogpu, set by the build workflow
#     from its gpu input, catches a CUDA image that lost its CUDA, and a CPU
#     image that gained one.
if [ -n "${CUDA_HOME:-}" ]; then has_gpu=cuda; else has_gpu=nogpu; fi
case "${EXPECT_GPU:-}" in
    cuda|nogpu)
        if [ "${EXPECT_GPU}" = "${has_gpu}" ]; then
            pass "GPU runtime: ${has_gpu}, as asked"
        else
            fail "GPU runtime: ${has_gpu}, but EXPECT_GPU=${EXPECT_GPU}"
        fi ;;
    *)  info "GPU runtime: ${has_gpu}" ;;
esac
if [ "${has_gpu}" = cuda ]; then
    if [ -d "${CUDA_HOME}" ] && [ -n "${CUDA_VERSION:-}" ] && nvcc --version > "${work}/nvcc.txt" 2>&1; then
        pass "CUDA_HOME=${CUDA_HOME}, CUDA_VERSION=${CUDA_VERSION}, nvcc $(sed -n 's/.*release \([0-9.]*\).*/\1/p' "${work}/nvcc.txt")"
    else
        fail "CUDA_HOME, CUDA_VERSION or nvcc is missing (CUDA_HOME='${CUDA_HOME}' CUDA_VERSION='${CUDA_VERSION:-}')"
    fi

    # The runtime libraries resolve through the linker cache, not only through
    # LD_LIBRARY_PATH, which a host-MPI launcher replaces -- and not to stubs/.
    for l in cudart cublas cublasLt cufft curand; do
        hit="$(ldconfig -p 2>/dev/null | sed -n "s/^.*lib${l}\.so\.[0-9][^ ]* .*=> //p" | grep -v '/stubs/' | head -1)"
        if [ -n "${hit}" ]; then
            pass "lib${l} resolves through the linker cache: ${hit}"
        else
            fail "lib${l} is not in the linker cache outside stubs/"
        fi
    done

    # Device code is built for every major architecture by default, and an
    # app's own -arch= replaces that.
    printf '__global__ void k(float *x) { x[threadIdx.x] *= 2.0f; }\nint main() { return 0; }\n' > "${work}/arch.cu"
    if nvcc -o "${work}/all" "${work}/arch.cu" > "${work}/arch.log" 2>&1 \
       && nvcc -arch=sm_90 -o "${work}/one" "${work}/arch.cu" >> "${work}/arch.log" 2>&1; then
        all="$(cuobjdump --list-elf "${work}/all" 2>/dev/null | grep -o 'sm_[0-9]*' | sort -u -V | tr '\n' ' ')"
        one="$(cuobjdump --list-elf "${work}/one" 2>/dev/null | grep -o 'sm_[0-9]*' | sort -u -V | tr '\n' ' ')"
        if [[ " ${all}" == *" sm_80 "* && " ${all}" == *" sm_90 "* ]]; then
            pass "nvcc builds for every major architecture by default (${all% })"
        else
            fail "nvcc's default architectures are '${all% }', not all-major (NVCC_PREPEND_FLAGS='${NVCC_PREPEND_FLAGS:-}')"
        fi
        if [ "${one}" = "sm_90 " ]; then
            pass "an app's -arch=sm_90 replaces the default"
        else
            fail "nvcc -arch=sm_90 built for '${one% }', not sm_90 alone"
        fi
    else
        fail "nvcc cannot compile a kernel"
        sed 's/^/      /' "${work}/arch.log" | tail -n 20
    fi

    # report_gpus runs.  Where there is no GPU, or the host's driver is not
    # visible, it says so and exits 2; that is the expected answer on a CI runner.
    if [ -x /container/bin/report_gpus ]; then
        /container/bin/report_gpus > "${work}/gpus.txt" 2>&1
        rc=$?
        head_line="$(grep -m1 '^report_gpus: .*devices=' "${work}/gpus.txt")"
        if [ -z "${head_line}" ]; then
            fail "report_gpus printed no header line (exit ${rc})"
            sed 's/^/      /' "${work}/gpus.txt"
        elif [ "${rc}" = 0 ]; then
            pass "report_gpus: $(grep -c ' device=' "${work}/gpus.txt") device(s), $(sed -n 's/.* kernel=\([^ ]*\).*/kernel \1/p' "${work}/gpus.txt")"
        elif [ "${rc}" = 2 ]; then
            pass "report_gpus runs; no usable GPU here: $(sed -n 's/.*\(status="[^"]*"\).*/\1/p' <<< "${head_line}")"
        else
            fail "report_gpus exited ${rc}"
            sed 's/^/      /' "${work}/gpus.txt"
        fi
    else
        fail "/container/bin/report_gpus is missing"
    fi

    case "${HEFFTE_ROOT:-}" in
        *-cuda) pass "HeFFTe is the CUDA build: ${HEFFTE_ROOT}" ;;
        *)      fail "HEFFTE_ROOT='${HEFFTE_ROOT:-}' is not HeFFTe's CUDA build" ;;
    esac
else
    skip "GPU checks: no CUDA in this image"
fi

echo "== the factory's own promises =="

# 12. conda, as asked for
if [ -d /container/miniforge ]; then has_conda=true; else has_conda=false; fi
case "${EXPECT_CONDA:-}" in
    true|false)
        if [ "${EXPECT_CONDA}" = "${has_conda}" ]; then
            pass "Miniforge present: ${has_conda}, as asked"
        else
            fail "Miniforge present: ${has_conda}, but EXPECT_CONDA=${EXPECT_CONDA}"
        fi ;;
    *)  info "Miniforge present: ${has_conda}" ;;
esac

# 13. plainuser owns a few entries, not the tree.  A recursive chown stores a
#     second copy of every file under /container in the final layer.
if id plainuser >/dev/null 2>&1; then
    owned="$(find /container -xdev -user plainuser 2>/dev/null | head -n 1001 | wc -l)"
    if [ "${owned}" -le 10 ]; then
        pass "plainuser owns ${owned} entries under /container (not the whole tree)"
    else
        fail "plainuser owns ${owned}$([ "${owned}" -gt 1000 ] && echo +) entries under /container -- a recursive chown is back"
    fi
else
    info "no plainuser in this image"
fi

echo
if [ "${nfail}" -eq 0 ]; then
    echo "base contract: all checks passed"
else
    echo "base contract: ${nfail} check(s) FAILED"
fi
[ "${nfail}" -eq 0 ]

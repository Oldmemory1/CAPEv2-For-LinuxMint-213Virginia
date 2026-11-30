# Linux Mint compatibility shim for the CAPEv2 installer scripts.
#
# Mint reports its own codename and release through lsb_release
# (e.g. virginia / 21.3), while third-party APT repositories and CAPE's
# optional download URLs only know the Ubuntu base values. Source this
# file in the shell that runs the installer (CWD must be /opt/CAPEv2):
#
#     cd /opt/CAPEv2
#     . ./cape-config.sh
#
# It replaces `lsb_release` with a shell function in the sourcing shell:
#
#     lsb_release -cs / -sc / --codename --short    virginia -> jammy
#     lsb_release -rs / -sr / --release --short     jammy -> 22.04
#                                                   noble -> 24.04
#                                                   focal -> 20.04
#
# Unknown Ubuntu codenames fall back to the real release value, and every
# other option (-a, -d, -i, -v, ...) is passed through unchanged, so
# `lsb_release -a` still reports the real Linux Mint identity.
#
# Scope and limitations:
#   - Only shells that explicitly source this file are affected. The
#     installers must source it themselves (cape2.sh and kvm-qemu.sh do).
#   - External processes such as add-apt-repository, apt or Python tools
#     are NOT affected: they still see virginia / 21.3.
#   - Active only when /etc/os-release has ID=linuxmint and a non-empty
#     UBUNTU_CODENAME; on Ubuntu and other distributions it is a no-op.
#   - POSIX sh / bash compatible; prints nothing when sourced.
if [ -r /etc/os-release ] && (
    . /etc/os-release 2>/dev/null
    [ "${ID:-}" = "linuxmint" ] && [ -n "${UBUNTU_CODENAME:-}" ]
); then
    # Import os-release values for the mappings below (Mint only).
    . /etc/os-release 2>/dev/null

    lsb_release() {
        case "${1:-}" in
            -cs|-sc)
                printf '%s\n' "$UBUNTU_CODENAME"
                ;;
            -rs|-sr)
                case "$UBUNTU_CODENAME" in
                    jammy) printf '%s\n' "22.04" ;;
                    noble) printf '%s\n' "24.04" ;;
                    focal) printf '%s\n' "20.04" ;;
                    *)     command lsb_release "$@" ;;
                esac
                ;;
            --codename)
                if [ "${2:-}" = "--short" ] && [ "$#" -eq 2 ]; then
                    printf '%s\n' "$UBUNTU_CODENAME"
                else
                    command lsb_release "$@"
                fi
                ;;
            --release)
                if [ "${2:-}" = "--short" ] && [ "$#" -eq 2 ]; then
                    case "$UBUNTU_CODENAME" in
                        jammy) printf '%s\n' "22.04" ;;
                        noble) printf '%s\n' "24.04" ;;
                        focal) printf '%s\n' "20.04" ;;
                        *)     command lsb_release "$@" ;;
                    esac
                else
                    command lsb_release "$@"
                fi
                ;;
            *)
                command lsb_release "$@"
                ;;
        esac
    }
fi

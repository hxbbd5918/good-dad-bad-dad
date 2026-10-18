# Unmodified config_get from OpenWrt v25.12.5 base-files.
# Copyright OpenWrt contributors; GPL-2.0. Test fixture only.
# Source: https://raw.githubusercontent.com/openwrt/openwrt/v25.12.5/package/base-files/files/lib/functions.sh
config_get() {
	case "$2${3:-$1}" in
		*[!A-Za-z0-9_]*) : ;;
		*)
			case "$3" in
				"") eval echo "\"\${CONFIG_${1}_${2}:-\${4}}\"";;
				*)  eval export ${NO_EXPORT:+-n} -- "${1}=\${CONFIG_${2}_${3}:-\${4}}";;
			esac
		;;
	esac
}

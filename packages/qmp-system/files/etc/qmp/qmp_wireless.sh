#!/bin/sh
##############################
# Global variables definition
##############################
QMP_PATH="/etc/qmp"
OWRT_WIRELESS_CONFIG="/etc/config/wireless"
TEMPLATE_BASE="$QMP_PATH/templates/wifi"
WIFI_DEFAULT_CONFIG="$QMP_PATH/templates/wifi/wireless.default.config"
TMP="/tmp"
QMPINFO="/etc/qmp/qmpinfo"

#######################
# Importing files
######################
SOURCE_WIRELESS=1
. $QMP_PATH/qmp_common.sh
[ -z "$SOURCE_NET" ] && . $QMP_PATH/qmp_network.sh
[ -z "$SOURCE_FUNCTIONS" ] && . $QMP_PATH/qmp_functions.sh

##############################
# Prepare wireless interface
#############################
# Delete the wifi-iface interface in /etc/config/wireless and create an empty one
# First parameter: device
qmp_prepare_wireless_iface() {
	local device=$1
	qmp_uci_test wireless.$device && qmp_uci_del_raw wireless.$device
	qmp_uci_set_raw wireless.$device=wifi-iface
}

# Convert OpenWrt's default wireless interface names (e.g. phy0-ap0, used
# since OpenWrt 23.05.6) into classic qMp interface names (e.g. wlan0),
# which do not contain hyphens and are valid UCI section names.
# Parameters:
#  1: detected wireless device/interface name
qmp_wifi_normalize_ifname() {
	local ifname="$1"
	if echo "$ifname" | grep -qE '^phy[0-9]+-'; then
		local phyindex="$(echo "$ifname" | sed -n 's/^phy\([0-9][0-9]*\)-.*/\1/p')"
		local suffix="$(echo "$ifname" | sed -n 's/^phy[0-9][0-9]*-//p')"
		if [ "$suffix" == "ap0" ]; then
			echo "wlan${phyindex}"
		else
			echo "wlan${phyindex}_$(echo "$suffix" | sed 's/[^A-Za-z0-9]/_/g')"
		fi
	else
		echo "$ifname"
	fi
}

# Return a device name that iwinfo/qmpinfo can query for hardware
# capabilities. When the configured wireless interface does not exist
# (yet) as a netdev, fall back to its phy name, looked up by MAC address.
# Parameters:
#  1: wireless device/interface name
#  2: MAC address of the wireless device
qmp_wifi_probe_ifname() {
	local device="$1"
	local mac="$(echo "$2" | tr 'A-F' 'a-f')"
	[ -e "/sys/class/net/$device/phy80211" ] && { echo "$device"; return; }
	local phy
	for phy in /sys/class/ieee80211/*; do
		[ -e "$phy/macaddress" ] || continue
		if [ "$(tr 'A-F' 'a-f' < "$phy/macaddress" 2>/dev/null)" == "$mac" ]; then
			basename "$phy"
			return
		fi
	done
	echo "$device"
}

################################
# function qmp_check_channel() #
################################
#
# Check if a specific channel and mode combination is valid for a wifi device.
# It returns the same channel if valid, or a valid channel otherwise.
#
# Parameters:
#  1: wireless device (e.g.: wlan0)
#  2: channel number
#  3: operation mode (e.g.: adhoc, 80211s_aplan, none)

qmp_check_channel() {
		local dev="$1"
		local right_channel="$2"
		local channel="$(echo $2 | tr -d b+-)"
		local ht40="$(echo $2 | tr -d b[0-9])"
		local m11b="$(echo $2 | tr -d [0-9]+-)"
		local mode="$3"
		[ ! -z "$channel" ] && chaninfo="$($QMPINFO channels $1 | grep "^$channel ")"

		# Checking if some thing related with channel is wrong
		local wrong=0
		[ -z "$channel" ] || [ -z "$chaninfo" ] && wrong=1
		[ "$mode" == "80211s" -o "$mode" == "80211s_aplan" ] && [ -z "$(echo $chaninfo | grep 80211s)" ] && wrong=1
		[ "$mode" == "adhoc" -o "$mode" == "adhoc_ap" ] && [ -z "$(echo $chaninfo | grep adhoc)" ] && wrong=1
		[ "$ht40" == "+" ] && [ -z "$(echo $chaninfo | grep +)" ] && wrong=1
		[ "$ht40" == "-" ] && [ -z "$(echo $chaninfo | grep -)" ] && wrong=1
		[ "$m11b" == "b" ] && [ $channel -gt 14 ] && wrong=1

		# If something wrong, asking for default parameter
		[ $wrong -ne 0 ] && right_channel="$(qmp_wifi_get_default channel $dev $mode)"

		echo "$right_channel"
}

#############################
# Configure driver from wifi
#############################
# This function reload modules from madwifi and mac80211
# Also depending on which driver is configured in config file, modifies the files from /etc/modules.d

qmp_configure_wifi_driver() {
	mac80211_modules="mac80211 ath ath5k ath9k_hw ath9k_common ath9k"
	madwifi_modules="ath_hal ath_ahb ath_pci"

	#Removing all modules
	echo "Removing wifi modules..."
	for m in $(qmp_reverse_order $mac80211_modules); do
		rmmod -f $m 2>/dev/null
	done
	for m in $(qmp_reverse_order $madwifi_modules); do
		rmmod -f $m 2>/dev/null
	done

	rmmod -a

	#Loading driver modules
	echo "Loading wifi modules..."
	driver="$(qmp_uci_get wireless.driver)"
	case $driver in
	"madwifi")
		mv /etc/modules.d/50-madwifi /etc/modules.d/22-madwifi 2>/dev/null
		for m in $madwifi_modules; do
			insmod $m
		done
		;;
	"mac80211")
		mv /etc/modules.d/22-madwifi /etc/modules.d/50-madwifi 2>/dev/null
		for m in $mac80211_modules; do
			insmod $m
		done
		;;
	*)
		qmp_error "Driver $driver not found"
		;;
	esac
}

########################################
# function qmp_configure_wifi_device() #
########################################
#
# Configure a wifi device according to qMp's config file
#
# Parameters:
#  1: wireless device number in qMp's config file

qmp_configure_wifi_device() {

	local id=$1
	local device="$(qmp_uci_get @wireless[$id].device)"

	if [ -z "$device" ]; then
		qmp_log "ERROR: @wireless[$id] has an empty device name, skipping"
		return 1
	fi

	local channel="$(qmp_uci_get @wireless[$id].channel)"
	local mac="$(qmp_uci_get @wireless[$id].mac)"
	local probe_device="$(qmp_wifi_probe_ifname "$device" "$mac")"

	echo ""
	echo "Configuring device #${1} (${device})"

	# Remove the wireless device in $device from the previous lan/wan/mesh groups
	# and put it in the appropriate ones according to the selected mode
	#
	# The possible modes are:
	# adhoc_ap ==> Ad hoc (mesh) + access point (LAN)
	# adhoc =====> Ad hoc (mesh)
	# ap ========> Access point (mesh)
	# aplan =====> Access point (LAN)
	# client ====> Client (mesh)
	# clientwan => Client (WAN)
	# 80211s ====> 802.11s (mesh)
	# 80211s_aplan ====> 802.11s (mesh) + access poin (LAN)
	# 80211s_adhoc ====> 802.11s (mesh) + adhoc (mesh)

	local mode="$(qmp_uci_get @wireless[$id].mode)"
  local dev_disabled="0"

	# Remove $device and derived interfaces from the previous lan/wan/mesh
	# groups, keeping the lists normalized.
	local allmeshdevs="$(qmp_uci_get interfaces.mesh_devices)"
	local meshdevs="$(qmp_remove_dev_from_list "$device" mesh "$allmeshdevs")"
	local allwandevs="$(qmp_uci_get interfaces.wan_devices)"
	local wandevs="$(qmp_remove_dev_from_list "$device" exact "$allwandevs")"
	local alllandevs="$(qmp_uci_get interfaces.lan_devices)"
	local landevs="$(qmp_remove_dev_from_list "$device" exact "$alllandevs")"

	case $mode in
		adhoc_ap)
			qmp_uci_set interfaces.mesh_devices "$meshdevs $device"
			qmp_uci_set interfaces.lan_devices  "$landevs $device"
			qmp_uci_set interfaces.wan_devices  "$wandevs"
			;;
		adhoc)
			qmp_uci_set interfaces.mesh_devices "$meshdevs $device"
			qmp_uci_set interfaces.lan_devices "$landevs"
			qmp_uci_set interfaces.wan_devices "$wandevs"
			;;
		80211s)
			qmp_uci_set interfaces.mesh_devices "$meshdevs $device"
			qmp_uci_set interfaces.lan_devices "$landevs"
			qmp_uci_set interfaces.wan_devices "$wandevs"
			;;
		80211s_aplan)
			qmp_uci_set interfaces.mesh_devices "$meshdevs $device"
			qmp_uci_set interfaces.lan_devices  "$landevs $device"
			qmp_uci_set interfaces.wan_devices  "$wandevs"
			;;
		80211s_adhoc)
			qmp_uci_set interfaces.mesh_devices "$meshdevs $device ${device}a"
			qmp_uci_set interfaces.lan_devices  "$landevs"
			qmp_uci_set interfaces.wan_devices  "$wandevs"
			;;
		ap)
			qmp_uci_set interfaces.mesh_devices "$meshdevs $device"
			qmp_uci_set interfaces.lan_devices "$landevs"
			qmp_uci_set interfaces.wan_devices "$wandevs"
			;;
		aplan)
			qmp_uci_set interfaces.lan_devices "$landevs $device"
			qmp_uci_set interfaces.mesh_devices "$meshdevs"
			qmp_uci_set interfaces.wan_devices "$wandevs"
			;;
		client)
			qmp_uci_set interfaces.mesh_devices "$meshdevs $device"
			qmp_uci_set interfaces.lan_devices "$landevs"
			qmp_uci_set interfaces.wan_devices "$wandevs"
			;;
		clientwan)
			qmp_uci_set interfaces.mesh_devices "$meshdevs"
			qmp_uci_set interfaces.lan_devices "$landevs"
			qmp_uci_set interfaces.wan_devices "$wandevs $device"
			;;
		none)
			qmp_uci_set interfaces.mesh_devices "$meshdevs"
			qmp_uci_set interfaces.lan_devices "$landevs"
			qmp_uci_set interfaces.wan_devices "$wandevs"
			echo "Interface $device is not managed by the qMp system"
      dev_disabled="1"
			;;
	esac

	# spliting channel in channel number and ht40 mode
	local channel_raw="$(qmp_uci_get @wireless[$id].channel)"
	local channel="$(echo $channel_raw | tr -d b+-)"

	# htmode and mode selection
	local ht40="$(echo $channel_raw | tr -d [0-9][A-z])"
	local mode11=""
	local htmode=""

	[ "$ht40" == "+" -o "$ht40" == "-" ] && {
		# Device is selected to use 40MHz channel
		htmode="HT40$ht40"

		[ $channel -lt 15 ] && {
		# If it is 2.4
			mode11="ng"
		} || {
		# If it is 5
			mode11="na"
		}

	} || {
		m11b="$(echo $channel_raw | tr -d [0-9]+-)"
		m11n="$($QMPINFO modes $probe_device | grep -c n)"
		[ "$m11b" == "b" ] && {
			# Mode 11b is forced
			htmode=""
			mode11="b"
		} || [ $m11n -eq 0 ] && {
			# Device is not 11n compatible
			htmode=""
			mode11="auto"
		} || {
			# Device is 11n compatible
			[ $channel -lt 15 ] && {
			# If it is 2.4
				htmode="HT20"
				mode11="ng"
			} || {
			# If it is 5
				htmode="HT20"
				mode11="na"
			}
		}
	}

	local name="$(qmp_uci_get @wireless[$id].name)"
	local essidap="$(qmp_uci_get @wireless[$id].essidap)"
	local mesh80211s="$(qmp_uci_get @wireless[$id].mesh80211s)"
	local meshkey="$(qmp_uci_get @wireless[$id].meshkey)"
	local driver="$(qmp_uci_get wireless.driver)"
	local country="$(qmp_uci_get wireless.country)"
	local mrate="$(qmp_uci_get wireless.mrate)"
	local bssid="$(qmp_uci_get wireless.bssid)"
	local txpower="$(qmp_uci_get @wireless[$id].txpower)"
	local network="$(qmp_get_virtual_iface $device)"
	local key="$(qmp_uci_get @wireless[$id].key)"
	[ $(echo "$key" | wc -c) -lt 8 ] && encrypt="none" || encrypt="psk2"
	( [ $(echo "$meshkey" | wc -c) -lt 8 ] || [ $(echo "$meshkey" | wc -c) -gt 63 ] ) && meshcrypt="none" || meshcrypt="sae"

	local dev_id="$(echo $device | tr -d [A-z])"
	dev_id=${dev_id:-$(date +%S)}
	local radio="radio$dev_id"

	echo "------------------------"
	echo "Device        $device"
	echo "Mac           $mac"
	echo "Mode          $mode"
	echo "Driver        $driver"
	echo "Channel       $channel"
	echo "Country       $country"
	echo "Network       $network"
	echo "AdHoc ESSID   $name"
	echo "AP ESSID      $essidap"
	echo "Mesh network" $mesh80211s
	echo "Mesh key"     $meshkey
	echo "HTmode        $htmode"
	echo "11mode        $mode11"
	echo "Mrate         $mrate"
  echo "Disabled      $dev_disabled"
	echo "------------------------"

	[ -z $essidap ] && essidap=$(echo ${name:0:29})"-AP"
	[ -z $mesh80211s ] && mesh80211s="qMp"

	local vap=0
	local ahl=0

	[ $mode == "adhoc_ap" ] && {
		mode="adhoc"
		vap=1
	}

	[ $mode == "80211s_aplan" ] && {
		mode="80211s"
		vap=1
	}

	[ $mode == "80211s_adhoc" ] && {
		mode="80211s"
		ahl=1
	}

	device_template="$TEMPLATE_BASE/device.$driver-$mode11"
	[ ! -f "$device_template" ] && qmp_error "Device template $device_template not found"

	cat $device_template | grep -v ^# | grep -v "^list " | sed \
	 -e s/"#QMP_RADIO"/"$radio"/ \
	 -e s/"#QMP_TYPE"/"$driver"/ \
	 -e s/"#QMP_MAC"/"$mac"/ \
	 -e s/"#QMP_CHANNEL"/"$channel"/ \
	 -e s/"#QMP_COUNTRY"/"$country"/ \
	 -e s/"#QMP_MRATE"/"$mrate"/ \
	 -e s/"#QMP_HTMODE"/"$htmode"/ \
	 -e s/"#QMP_TXPOWER"/"$txpower"/ > $TMP/qmp_wifi_device
  echo "wireless.$radio.disabled="$dev_disabled >> $TMP/qmp_wifi_device

  [ $mode != "none" ] && {
    echo $device
  iface_template="$TEMPLATE_BASE/iface.$mode"
  [ ! -f "$iface_template" ] && qmp_error "Interface template $iface_template not found"
  echo $device
	qmp_prepare_wireless_iface $device

	echo "Mode is $mode"
	[ "$vap" == 1 ] && echo "plus AP mode"
	[ "$ahl" == 1 ] && echo "plus legacy mode"
	echo "Network is $network"

	cat $iface_template | grep -v ^# | sed \
	 -e s/"#QMP_RADIO"/"$radio"/ \
	 -e s/"#QMP_DEVICE"/"$device"/ \
	 -e s/"#QMP_IFNAME"/"$device"/ \
	 -e s/"#QMP_SSID"/"$(echo "${name:0:32}" | sed -e 's|/|\\/|g')"/ \
	 -e s/"#QMP_APSSID"/"$(echo "${essidap:0:32}" | sed -e 's|/|\\/|g')"/ \
	 -e s/"#QMP_MSSID"/"$(echo "${mesh80211s:0:32}" | sed -e 's|/|\\/|g')"/ \
	 -e s/"#QMP_MKEY"/"$(echo "${meshkey:0:63}" | sed -e 's|/|\\/|g')"/ \
	 -e s/"#QMP_MCRYPT"/"$meshcrypt"/ \
	 -e s/"#QMP_BSSID"/"$bssid"/ \
	 -e s/"#QMP_NETWORK"/"$network"/ \
	 -e s/"#QMP_ENC"/"$encrypt"/ \
	 -e s/"#QMP_KEY"/"$key"/ \
	 -e s/"#QMP_MODE"/"$mode"/ > $TMP/qmp_wifi_iface
	}

	# If virtual AP interface has to be configured
  vap_template="$TEMPLATE_BASE/iface.ap"
  [ ! -f "$vap_template" ] && qmp_error "Virtual AP template $vap_template not found"
	[ "$vap" == "1" ] && {
		qmp_prepare_wireless_iface ${device}ap
		cat $vap_template | grep -v ^# | sed \
	 	 -e s/"#QMP_RADIO"/"$radio"/ \
		 -e s/"#QMP_DEVICE"/"${device}ap"/ \
		 -e s/"#QMP_IFNAME"/"${device}ap"/ \
	 	 -e s/"#QMP_APSSID"/"$(echo "${essidap:0:32}" | sed -e 's|/|\\/|g')"/ \
		 -e s/"#QMP_NETWORK"/"lan"/ \
		 -e s/"#QMP_ENC"/"$encrypt"/ \
		 -e s/"#QMP_KEY"/"$key"/ \
		 -e s/"#QMP_MODE"/"ap"/ >> $TMP/qmp_wifi_iface
	}

	# If legacy Ad hoc interface has to be configured
  ahl_template="$TEMPLATE_BASE/iface.adhoclegacy"
  [ ! -f "$ahl_template" ] && qmp_error "Legacy Ad hoc mesh template $ahl_template not found"
	[ "$ahl" == "1" ] && {
		qmp_prepare_wireless_iface ${device}a
		cat $ahl_template | grep -v ^# | sed \
		 -e s/"#QMP_RADIO"/"$radio"/ \
		 -e s/"#QMP_DEVICE"/"${device}a"/ \
		 -e s/"#QMP_IFNAME"/"${device}a"/ \
		 -e s/"#QMP_SSID"/"$(echo "${name:0:32}" | sed -e 's|/|\\/|g')"/ \
		 -e s/"#QMP_BSSID"/"$bssid"/ \
		 -e s/"#QMP_NETWORK"/"${network}a"/ \
		 -e s/"#QMP_MODE"/"adhoc"/ >> $TMP/qmp_wifi_iface
	}

	qmp_uci_import $TMP/qmp_wifi_iface
	qmp_uci_import $TMP/qmp_wifi_device
	# List arguments (needed for HT capab)
	cat $device_template | grep -v ^# | grep "^list " | sed s/"^list "//g | sed \
	 -e s/"#QMP_RADIO"/"$radio"/ | while read l; do
		qmp_uci_add_list_raw $l
	done
	uci reorder wireless.$radio=0
	#uci reorder wireless.@wifi-iface[$index]=16
	uci commit wireless
}

# Aborts with an error when qmp.@wireless sections are configured but
# none of them resolves to a present wireless device, so callers do not
# rewrite the wireless or network configuration for missing devices
# (issue #529). A section resolves when its MAC address matches the
# usable MAC of a present wireless device or of a present wireless phy
# (the phy remains when a failed mode switch dropped the netdev, and
# the rest of the configuration probes phys the same way), or when its
# device name matches a present wireless device with a usable MAC
# (directly or after qMp interface name normalization). When no
# wireless device is configured in qmp config, there is nothing to
# check.
qmp_check_configured_wifi_devices() {
	local j=0 device mac phydev m resolved=0
	local present_macs present_devices="" phy_macs=""

	if ! qmp_uci_test qmp.@wireless[0]; then
		return 0
	fi

	present_macs="$(qmp_get_wifi_mac_devices | tr 'A-F' 'a-f' | sort -u)"
	for m in $present_macs; do
		phydev="$(qmp_get_dev_from_wifi_mac $m)"
		[ -n "$phydev" ] && present_devices="$present_devices $phydev"
	done

	# Collect the MACs of the present phys as well. The phy and its MAC
	# survive situations where the netdev is gone (for instance a mode
	# switch that failed and dropped the virtual interface), so a
	# configured section resolving to a present phy means the device
	# exists and qmp_configure_wifi can recreate the netdev. A device
	# that is truly absent has no phy either.
	if [ -d /sys/class/ieee80211 ]; then
		for phydev in /sys/class/ieee80211/*; do
			[ -f "$phydev/macaddress" ] || continue
			m="$(cat "$phydev/macaddress" 2>/dev/null | tr 'A-F' 'a-f')"
			case "$m" in
				""|00:00:00:00:00:00)
					qmp_log "Skipping $phydev: no usable MAC address"
					continue ;;
			esac
			! qmp_is_in "$m" $phy_macs && phy_macs="$phy_macs $m"
		done
	fi

	while qmp_uci_test qmp.@wireless[$j]; do
		device="$(qmp_uci_get @wireless[$j].device)"
		mac="$(qmp_uci_get @wireless[$j].mac | tr 'A-F' 'a-f')"

		if [ -n "$mac" ] && qmp_is_in "$mac" $present_macs $phy_macs; then
			resolved=1
			break
		fi

		if [ -n "$device" ]; then
			for phydev in $present_devices; do
				if [ "$phydev" = "$device" ]; then
					resolved=1
					break
				fi
				if [ "$(qmp_wifi_normalize_ifname "$phydev")" = "$device" ]; then
					resolved=1
					break
				fi
			done
			[ "$resolved" = "1" ] && break
		fi

		j=$(( $j + 1 ))
	done

	if [ "$resolved" = "0" ]; then
		qmp_error "No configured wireless device is present, aborting"
	fi
	return 0
}

#############################
# Configure all wifi devices
#############################
#This function search for all wifi devices and leave them configured according qmp config file

qmp_configure_wifi() {

	if ! qmp_uci_test qmp.@wireless[0]; then
		echo ""
		echo "No WiFi devices configured in qMp config file, leaving $OWRT_WIRELESS_CONFIG unchanged"
		return
	fi

	# Leave the wireless and network configuration untouched if no
	# configured wireless device is present (issue #529)
	qmp_check_configured_wifi_devices

	echo "Backing up current wireless config file to: $OWRT_WIRELESS_CONFIG.qmp_backup"
	cp $OWRT_WIRELESS_CONFIG $OWRT_WIRELESS_CONFIG.qmp_backup 2>/dev/null
	echo "" > $OWRT_WIRELESS_CONFIG

	local j=0

	while qmp_uci_test qmp.@wireless[$j]; do
		qmp_configure_wifi_device $j
		j=$(( $j + 1 ))
	done

	echo ""
	echo "Done: all WiFi devices configured"
}

####################
# Get default values
####################
# This function returns the default values
#  - first parameter: is always what are you asking for (mode, channel, name,...)
#  - second parameter: is device name, only needed by mode and channel
#  - third parameter: is configured mode, only needed by channel

qmp_wifi_get_default() {
	local what="$1"
	local device="$2"
	qmp_log "Getting default ${what} for device ${device}"

	# WIRELESS MODE
	#
	# The default wireless mode depends on the following criteria:
	#  - Only 1 device:
	#		 · If 5 GHz-capable: 802.11s (mesh) on the 5 GHz band
	#		 · Otherwise: 802.11s (mesh) + AP (LAN) on the 2.4 GHz band
	#  - Two or more devices:
	#    · Depending on the device's capabilities and on the other devices'

	#  if only 1 bg device = ap
	#  else depending on index

	if [ "$what" == "mode" ]; then
		# Count the total number of devices, single-band 802.11a/an/ac devices,
		# single-band 802.11b/bg/bgn and dual-band 802.11ab/abg/abgn/ac devices.
		local devices=0
		local a_devices=0
		local bg_devices=0
		local abg_devices=0
		for wd in $(qmp_get_present_wifi_devices); do
			devices=$(( $devices + 1 ))
			a_devices=$(( $a_devices + $($QMPINFO modes $wd | egrep "a" | egrep -v "b|g" -c) ))
			bg_devices=$(( $bg_devices + $($QMPINFO modes $wd | egrep -v "a" | egrep "b|g" -c) ))
			abg_devices=$(( $abg_devices + $($QMPINFO modes $wd | egrep "a" | egrep "b|g" -c) ))
		done

		local index=$(echo $device | tr -d [A-z])


		# Only one device: if 5 GHz-capable, then 80211s; otherwise 80211s_aplan
		if [ $devices -eq 1 ]; then
			[ $bg_devices -eq 0 ] && echo "80211s" || echo "80211s_aplan"
		else

			# If current device is 5 GHz-capable only, then 80211s
			a_this_device=$($QMPINFO modes $device | egrep "a" | egrep -v "b|g" -c)
			if [ $a_this_device -eq 1 ]; then
				echo "80211s"
			else

				# If current device is 2.4 GHz-capable only => 80211s_aplan
				bg_this_device=$($QMPINFO modes $device | egrep -v "a" | egrep "b|g" -c)
				if [ $bg_this_device -eq 1 ]; then
					echo "80211s_aplan"
				else

					# If current device is dual-band capable only => depends on the other devices

					# If there are no other only 5 GHz-capable devices => 80211s
					if [ $a_devices -eq 0 ] && [ $abg_devices -eq 1 ]; then
						echo "80211s"
					else

						# If there are no other only 2.4 GHz-capable devices => 80211s_aplan
						if [ $bg_devices -eq 0 ] && [ $abg_devices -eq 1 ]; then
							echo "80211s_aplan"
						else

							# If all the devices are dual-band capable => first device 80211s, the rest 80211s_aplan
							if [ $abg_devices -eq $devices ]; then
								[ $index == 0 ] && echo "80211s" || echo "80211s_aplan"
							else

								# This should never happen
								echo "80211s_aplan"
		fi;fi;fi;fi;fi;fi

	# WIRELESS CHANNEL
	#
	# The default wireless channel depends on the card and on the configured mode:
	#
	#  Highest channel -> adhoc or not-configured
	#  Lower channel -> ap

	elif [ "$what" == "channel" ]; then
		[ -z "$device" ] && qmp_error "Device not found?"
		local mode="$3"

		# we are using index var to put devices in different channels
		local index=$(echo $device | tr -d [A-z])
		index=${index:-0}

		# QMPINFO returns a list of avaiable channels in this format: 120 ht40+ adhoc 80211s
		# this is the command line used to get available channels from a device
		local channels_cmd="$QMPINFO channels $device"
		local num_channels=$($channels_cmd | wc -l)

		# number of channels for AP is 11 or the number of channels available if less
		local num_channels_ap=$num_channels
		[ $num_channels_ap -gt 11 ] && num_channels_ap=11

		# use 40 Mhz of channel size (802.11n)
		local ht40="" # ht40+/ht40-

		# channel AdHoc is the last available (qmp_tac = inverse order) plus index*2+1 (1 3 5 ...)
		[ "$mode" == "adhoc" ] || [ "$mode" == "80211s" ] || [ -z "$mode" ] && {
			qmp_log "Getting default ${what} for device ${device} in mode ${mode}"

			#this is global
			ADHOC_INDEX=${ADHOC_INDEX:-0}

			channel_info="$(qmp_tac $channels_cmd | grep adhoc | awk NR==${ADHOC_INDEX}+${ADHOC_INDEX}*2+1)"

			ADHOC_INDEX=$(($ADHOC_INDEX+1))
			# c is the channel number, checking if it is 802.11bg
			# in such case it will be 1, 6 and 11 for performance and coexistence with other networks
			c="$(echo $channel_info | cut -d' ' -f1)"
			[ $c -lt 14 ] && {
				qmp_log "Using adhoc device in 802.11bg mode"
				if [ $c -lt 5 ]; then c=1
				else if [ $c -lt 9 ]; then c=6
				else c=11
				fi; fi
			ADHOC_BG_USED="$c"
			channel_info="$c $(echo $channel_info | cut -d' ' -f2-)"

			} || {
				# let's see if we can use ht40 mode
				ht40="$(echo $channel_info | cut -d' ' -f2)"
			}

		}

		# channel AP = ( node_id + index*3 ) % ( num_channels_ap) + 1
		# channel is 1, 6 or 11 for coexistence and performance
		[ "$mode" = "ap" -o "$mode" = "adhoc_ap" -o "$mode" = "80211s_aplan" ] && {
			qmp_log "Getting default ${what} for device ${device} in mode ${mode}"

			AP_INDEX=${AP_INDEX:-0}

			# if there is only one wifi device, configure a static channel (it will be used as adhoc_ap)
			if [ $($QMPINFO devices wifi | wc -l) -eq 1 ]; then
				c=1
			else
				c=$(((($(qmp_get_dec_node_id)+$AP_INDEX*3) % $num_channels_ap) +1))
				AP_INDEX=$(($AP_INDEX+1))

				if [ $c -lt 5 ]; then c=1
				else if [ $c -lt 9 ]; then c=6
				else c=11
				fi; fi

				#if the resulting channel is used by adhoc, selecting another one
				[ -n "$ADHOC_BG_USED" ] && [ $ADHOC_BG_USED -eq $c ] && \
				( [ $c -lt 7 ] && c=$(($c+5)) || c=$(($c-5)) )
			fi

			channel_info="$($channels_cmd | awk NR==$c)"
		}

		# if there is some problem, channel 6 is used
		if [ -z "$channel_info" ]; then
			qmp_log "Warning, no usable channels found in device $device "
			[ "$1" == "channel" ] && echo "6"
			return
		fi

		channel="$(echo $channel_info | cut -d' ' -f1)"
		# Temporary fix for #336
		#[ "$ht40" == "ht40+" ] && channel="${channel}+"
		#[ "$ht40" == "ht40-" ] && channel="${channel}-"
		[ "$ht40" == "ht40+" ] && channel="${channel}"
		[ "$ht40" == "ht40-" ] && channel="${channel}"

		echo "$channel"

	# REST OF DEFAULT VAULES
	# The rest of default values are taken from the template
	else
		[ ! -f "$WIFI_DEFAULT_CONFIG" ] && qmp_error "Template not found $WIFI_DEFAULT_CONFIG"
		cat $WIFI_DEFAULT_CONFIG | grep $what | cut -d' ' -f2
	fi
}

qmp_reset_wifi() {
	#Generating default wifi configuration
	country="$(uci get qmp.wireless.country 2>/dev/null)"
	country="${country:-US}"

	mv /etc/config/wireless /tmp/wireless.old
	wifi config
	sed -i s/"disabled '1'"/"country $country"/g /etc/config/wireless
	wifi
	sleep 5
}

# Returns the wireless interfaces which are both live in netifd and present
# in the kernel. During early boot the driver can leave a default netdev
# (usually wlan0) behind before netifd has configured the radio, while ubus
# can briefly announce an ifname before it exists. Only the intersection is
# safe to use for MAC/capability detection.
qmp_get_ready_wifi_devices() {
	local ifname

	for ifname in $(ubus call network.wireless status 2>/dev/null |
		jsonfilter -e '@.*.interfaces.*.ifname' 2>/dev/null); do
		[ -e "/sys/class/net/$ifname/phy80211" ] && echo "$ifname"
	done | sort -u
}

# Waits, bounded, for the WiFi devices to come up: some devices take
# their wireless interfaces minutes to appear after "wifi up" (qMp-2820)
qmp_wait_wifi_devices() {
	local expected=0 tries=0 radio i count

	# Only wait for the radios not disabled in /etc/config/wireless
	for radio in $(uci show wireless 2>/dev/null | grep "=wifi-device" \
		| cut -d= -f1 | cut -d. -f2); do
		[ "$(uci get wireless.$radio.disabled 2>/dev/null)" = "1" ] \
			|| expected=$((expected + 1))
	done

	# One interface is enough per radio: count distinct phys, not netdevs.
	# Ignore kernel-only orphan netdevs and ubus-only phantom interfaces.
	while [ $tries -lt "${QMP_WIFI_WAIT_TRIES:-60}" ]; do
		count=$(
			for i in $(qmp_get_ready_wifi_devices); do
				readlink "/sys/class/net/$i/phy80211" 2>/dev/null
			done | sort -u | wc -l
		)
		if [ "$count" -ge "$expected" ]; then
			[ $tries -gt 0 ] && echo "WiFi devices ready after $((tries * 3)) seconds"
			return 0
		fi
		[ $tries -eq 0 ] \
			&& echo "Waiting for the WiFi devices ($count of $expected)..."
		sleep 3
		tries=$((tries + 1))
	done

	echo "Timed out waiting for the WiFi devices, continuing anyway"
	return 0
}

qmp_configure_wifi_initial() {

	#First we are going to configure default parameters if they are not present
	[ -z "$(qmp_uci_get wireless)" ] && qmp_uci_set wireless qmp
	[ -z "$(qmp_uci_get wireless.driver)" ] && qmp_uci_set wireless.driver $(qmp_wifi_get_default driver)
	[ -z "$(qmp_uci_get wireless.country)" ] && qmp_uci_set wireless.country $(qmp_wifi_get_default country)
	[ -z "$(qmp_uci_get wireless.bssid)" ] && qmp_uci_set wireless.bssid $(qmp_wifi_get_default bssid)
	[ -z "$(qmp_uci_get wireless.mrate)" ] && qmp_uci_set wireless.mrate $(qmp_wifi_get_default mrate)

	#Changing to configured countrycode
	iw reg set $(qmp_uci_get wireless.country)

	# Wait for the (possibly slow) WiFi devices to come up
	qmp_wait_wifi_devices

	macs="$(qmp_get_wifi_mac_devices | uniq)"

	#Looking for configured devices
	id_configured=""
	to_configure=""
	for m in $macs; do
		case "$m" in
			""|00:00:00:00:00:00)
				qmp_log "Skipping wireless device: no usable MAC address"
				continue ;;
		esac
		device="$(qmp_get_dev_from_wifi_mac $m)"
		if [ -z "$device" ]; then
			qmp_log "Skipping wireless device $m: no netdev found"
			continue
		fi
		found=0
		j=0
		while [ ! -z "$(qmp_uci_get @wireless[$j])" ]; do
			configured_mac="$(qmp_uci_get @wireless[$j].mac | tr [A-Z] [a-z])"
			if [ "$configured_mac" == "$m" ]; then
				#If we found configured device, we are going to check all needed parameters
				found=1
				# Keep the configured device name. The netdev found by
				# MAC can be a derived virtual interface of the same
				# radio (for instance wlan0ap while the base wlan0 is
				# still missing), and storing such a name in the section
				# corrupts the configuration (issue #529). The name is
				# only taken from the netdev, after normalization, when
				# the section has no device name of its own.
				qmpdevice="$(qmp_uci_get @wireless[$j].device)"
				qmpdevice="$(qmp_wifi_normalize_ifname "$qmpdevice")"
				[ -z "$qmpdevice" ] && qmpdevice="$(qmp_wifi_normalize_ifname "$device")"
				id_configured="$id_configured $j"
				echo "Found configured device: $m"
			        [ -z "$(qmp_uci_get @wireless[$j].mode)" ] && qmp_uci_set @wireless[$j].mode $(qmp_wifi_get_default mode $device)
        			[ -z "$(qmp_uci_get @wireless[$j].name)" ] && qmp_uci_set @wireless[$j].name $(qmp_wifi_get_default name)
				[ -z "$(qmp_uci_get @wireless[$j].txpower)" ] && qmp_uci_set @wireless[$j].txpower $(qmp_wifi_get_default txpower)

				# If channel is configured, we are going to check it
				# if not, using default one
				sleep 1 && mode="$(qmp_uci_get @wireless[$j].mode)"
				channel="$(qmp_uci_get @wireless[$j].channel)"
				if [ -z "$channel" ]; then
					 qmp_uci_set @wireless[$j].channel $(qmp_wifi_get_default channel $device $mode)

				else
					newchan="$(qmp_check_channel $device $channel $mode)"
					if [ "$newchan" != "$channel" ]; then
						qmp_log "Warning: Channel $channel for device $device in mode $mode is not right, using default one"
						qmp_uci_set @wireless[$j].channel $newchan
					fi
				fi

				qmp_uci_set @wireless[$j].device $qmpdevice
				break
			fi
			j=$(( $j + 1 ))
		done

		[ $found -eq 0 ] && to_configure="$to_configure $m"
	done

	#Configuring devices not found before
	for m in $to_configure; do
		device=$(qmp_get_dev_from_wifi_mac $m)
		if [ -z "$device" ]; then
			qmp_log "Skipping wireless device $m: no netdev found"
			continue
		fi
		qmpdevice="$(qmp_wifi_normalize_ifname "$device")"
		echo "Configuring device: $device | $m"
		[ "$qmpdevice" != "$device" ] && echo "Using qMp interface name: $qmpdevice"
		#Looking for a free slot to put new configuration
		j=0
		while [ ! -z "$(echo $id_configured | grep $j)" ]; do j=$(( $j +1 )); done
		#Now we have a free slot, let's go to configure device
		[ -z "$(qmp_uci_get @wireless[$j])" ] && qmp_uci_add wireless
		[ -z "$(qmp_uci_get @wireless[$j].mode)" ] && qmp_uci_set @wireless[$j].mode $(qmp_wifi_get_default mode $device)
		[ -z "$(qmp_uci_get @wireless[$j].name)" ] && qmp_uci_set @wireless[$j].name $(qmp_wifi_get_default name)
		[ -z "$(qmp_uci_get @wireless[$j].txpower)" ] && qmp_uci_set @wireless[$j].txpower $(qmp_wifi_get_default txpower)
		sleep 1 && mode="$(qmp_uci_get @wireless[$j].mode)"
		channel="$(qmp_uci_get @wireless[$j].channel)"
		[ -z "$channel" ] && channel=$(qmp_wifi_get_default channel $device $mode)
		qmp_uci_set @wireless[$j].channel "$(qmp_check_channel $device $channel $mode)"
		qmp_uci_set @wireless[$j].mac $m
		qmp_uci_set @wireless[$j].device $qmpdevice
		id_configured="$id_configured $j"
	done
}

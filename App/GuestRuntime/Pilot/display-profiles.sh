# The bootstrap and X11 session use the same fixed profile settings.
select_display_profile() {
    display_mode=$1
    display_dpi=
    case "$display_mode" in
        standard)
            display_width=1280
            display_height=800
            ;;
        sharp)
            display_width=1920
            display_height=1200
            ;;
        qhd)
            display_width=2560
            display_height=1440
            ;;
        uhd)
            display_width=3840
            display_height=2160
            display_dpi=192
            ;;
        *) return 1 ;;
    esac
}

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum AppLocale {
    En,
    Ru,
    Es,
    Ar,
    Hi,
    Fr,
    De,
    ZhHans,
    Id,
}

impl AppLocale {
    pub const ALL: [AppLocale; 9] = [
        AppLocale::En,
        AppLocale::Ru,
        AppLocale::Es,
        AppLocale::Ar,
        AppLocale::Hi,
        AppLocale::Fr,
        AppLocale::De,
        AppLocale::ZhHans,
        AppLocale::Id,
    ];

    pub fn code(self) -> &'static str {
        match self {
            Self::En => "en",
            Self::Ru => "ru",
            Self::Es => "es",
            Self::Ar => "ar",
            Self::Hi => "hi",
            Self::Fr => "fr",
            Self::De => "de",
            Self::ZhHans => "zh-Hans",
            Self::Id => "id",
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::En => "English",
            Self::Ru => "Русский",
            Self::Es => "Español",
            Self::Ar => "العربية",
            Self::Hi => "हिन्दी",
            Self::Fr => "Français",
            Self::De => "Deutsch",
            Self::ZhHans => "简体中文",
            Self::Id => "Bahasa Indonesia",
        }
    }

    pub fn is_rtl(self) -> bool {
        matches!(self, Self::Ar)
    }

    pub fn from_env() -> Self {
        let lang = std::env::var("LC_ALL")
            .or_else(|_| std::env::var("LANG"))
            .unwrap_or_default()
            .to_ascii_lowercase();
        if lang.starts_with("ru") {
            Self::Ru
        } else if lang.starts_with("es") {
            Self::Es
        } else if lang.starts_with("ar") {
            Self::Ar
        } else if lang.starts_with("hi") {
            Self::Hi
        } else if lang.starts_with("fr") {
            Self::Fr
        } else if lang.starts_with("de") {
            Self::De
        } else if lang.starts_with("zh") {
            Self::ZhHans
        } else if lang.starts_with("id") {
            Self::Id
        } else {
            Self::En
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub struct Strings {
    pub app_title: &'static str,
    pub join_placeholder: &'static str,
    pub join_button: &'static str,
    pub instant_meeting: &'static str,
    pub mute_mic: &'static str,
    pub unmute_mic: &'static str,
    pub camera_on: &'static str,
    pub camera_off: &'static str,
    pub share_screen: &'static str,
    pub stop_share: &'static str,
    pub leave_call: &'static str,
    pub show_pip: &'static str,
    pub notes_tab: &'static str,
    pub history_tab: &'static str,
    pub assistant_tab: &'static str,
    pub settings_tab: &'static str,
    pub saved_on_device: &'static str,
    pub invite_copied_toast: &'static str,
}

pub fn strings(locale: AppLocale) -> Strings {
    match locale {
        AppLocale::Ru => Strings {
            app_title: "Rock’n’Roll",
            join_placeholder: "Вставьте ссылку на встречу или джем…",
            join_button: "Войти (микрофон выкл.)",
            instant_meeting: "Мгновенная встреча",
            mute_mic: "Выкл. микрофон",
            unmute_mic: "Вкл. микрофон",
            camera_on: "Камера вкл.",
            camera_off: "Камера выкл.",
            share_screen: "Экран",
            stop_share: "Стоп экран",
            leave_call: "Выйти",
            show_pip: "Мини-окно",
            notes_tab: "Заметки",
            history_tab: "История",
            assistant_tab: "Ассистент",
            settings_tab: "Настройки",
            saved_on_device: "Сохранено на устройстве",
            invite_copied_toast: "Ссылка-приглашение скопирована",
        },
        AppLocale::Ar => Strings {
            app_title: "Rock’n’Roll",
            join_placeholder: "ألصق رابط الدعوة للاجتماع…",
            join_button: "انضمام (مكتوم)",
            instant_meeting: "اجتماع فوري",
            mute_mic: "كتم الصوت",
            unmute_mic: "إلغاء الكتم",
            camera_on: "تشغيل الكاميرا",
            camera_off: "إيقاف الكاميرا",
            share_screen: "مشاركة الشاشة",
            stop_share: "إيقاف المشاركة",
            leave_call: "مغادرة",
            show_pip: "صورة داخل صورة",
            notes_tab: "الملاحظات",
            history_tab: "السجل",
            assistant_tab: "المساعد",
            settings_tab: "الإعدادات",
            saved_on_device: "محفوظ على الجهاز",
            invite_copied_toast: "تم نسخ رابط الدعوة",
        },
        AppLocale::Es => Strings {
            app_title: "Rock’n’Roll",
            join_placeholder: "Pega el enlace de invitación…",
            join_button: "Unirse (silenciado)",
            instant_meeting: "Reunión instantánea",
            mute_mic: "Silenciar",
            unmute_mic: "Activar micro",
            camera_on: "Cámara",
            camera_off: "Cámara apagada",
            share_screen: "Compartir pantalla",
            stop_share: "Dejar de compartir",
            leave_call: "Salir",
            show_pip: "PiP flotante",
            notes_tab: "Notas",
            history_tab: "Historial",
            assistant_tab: "Asistente",
            settings_tab: "Ajustes",
            saved_on_device: "Guardado en el dispositivo",
            invite_copied_toast: "Enlace de invitación copiado",
        },
        AppLocale::Fr => Strings {
            app_title: "Rock’n’Roll",
            join_placeholder: "Coller le lien d’invitation…",
            join_button: "Rejoindre (muet)",
            instant_meeting: "Réunion instantanée",
            mute_mic: "Couper le micro",
            unmute_mic: "Activer le micro",
            camera_on: "Caméra",
            camera_off: "Caméra coupée",
            share_screen: "Partager l’écran",
            stop_share: "Arrêter le partage",
            leave_call: "Quitter",
            show_pip: "PiP flottant",
            notes_tab: "Notes",
            history_tab: "Historique",
            assistant_tab: "Assistant",
            settings_tab: "Paramètres",
            saved_on_device: "Enregistré sur l’appareil",
            invite_copied_toast: "Lien d’invitation copié",
        },
        AppLocale::De => Strings {
            app_title: "Rock’n’Roll",
            join_placeholder: "Einladungslink einfügen…",
            join_button: "Beitreten (stumm)",
            instant_meeting: "Sofort-Meeting",
            mute_mic: "Stummschalten",
            unmute_mic: "Mikro aktivieren",
            camera_on: "Kamera ein",
            camera_off: "Kamera aus",
            share_screen: "Bildschirm teilen",
            stop_share: "Freigabe beenden",
            leave_call: "Verlassen",
            show_pip: "Schwebendes PiP",
            notes_tab: "Notizen",
            history_tab: "Verlauf",
            assistant_tab: "Assistent",
            settings_tab: "Einstellungen",
            saved_on_device: "Auf Gerät gespeichert",
            invite_copied_toast: "Einladungslink kopiert",
        },
        AppLocale::Hi => Strings {
            app_title: "Rock’n’Roll",
            join_placeholder: "मीटिंग आमंत्रण लिंक पेस्ट करें…",
            join_button: "जुड़ें (म्यूट)",
            instant_meeting: "तत्काल मीटिंग",
            mute_mic: "माइक म्यूट करें",
            unmute_mic: "माइक अनम्यूट करें",
            camera_on: "कैमरा चालू",
            camera_off: "कैमरा बंद",
            share_screen: "स्क्रीन साझा करें",
            stop_share: "साझा रोकें",
            leave_call: "छोड़ें",
            show_pip: "फ़्लोटिंग PiP",
            notes_tab: "नोट्स",
            history_tab: "इतिहास",
            assistant_tab: "सहायक",
            settings_tab: "सेटिंग्स",
            saved_on_device: "डिवाइस पर सहेजा गया",
            invite_copied_toast: "आमंत्रण लिंक कॉपी किया गया",
        },
        AppLocale::ZhHans => Strings {
            app_title: "Rock’n’Roll",
            join_placeholder: "粘贴会议邀请链接…",
            join_button: "静音加入",
            instant_meeting: "即时会议",
            mute_mic: "静音",
            unmute_mic: "取消静音",
            camera_on: "开启摄像头",
            camera_off: "关闭摄像头",
            share_screen: "共享屏幕",
            stop_share: "停止共享",
            leave_call: "离开",
            show_pip: "悬浮画中画",
            notes_tab: "笔记",
            history_tab: "历史",
            assistant_tab: "助手",
            settings_tab: "设置",
            saved_on_device: "已保存在设备",
            invite_copied_toast: "已复制邀请链接",
        },
        AppLocale::Id => Strings {
            app_title: "Rock’n’Roll",
            join_placeholder: "Tempel tautan undangan rapat…",
            join_button: "Gabung (bisu)",
            instant_meeting: "Rapat Instan",
            mute_mic: "Bisukan mikrofon",
            unmute_mic: "Aktifkan mikrofon",
            camera_on: "Kamera aktif",
            camera_off: "Kamera mati",
            share_screen: "Bagikan layar",
            stop_share: "Hentikan berbagi",
            leave_call: "Keluar",
            show_pip: "PiP mengambang",
            notes_tab: "Catatan",
            history_tab: "Riwayat",
            assistant_tab: "Asisten",
            settings_tab: "Pengaturan",
            saved_on_device: "Tersimpan di perangkat",
            invite_copied_toast: "Tautan undangan disalin",
        },
        AppLocale::En => Strings {
            app_title: "Rock’n’Roll",
            join_placeholder: "Paste meeting or jam invitation URL…",
            join_button: "Join Muted",
            instant_meeting: "Instant Meeting",
            mute_mic: "Mute Mic",
            unmute_mic: "Unmute Mic",
            camera_on: "Camera On",
            camera_off: "Camera Off",
            share_screen: "Share Screen",
            stop_share: "Stop Share",
            leave_call: "Leave",
            show_pip: "Floating PiP",
            notes_tab: "Notes",
            history_tab: "History",
            assistant_tab: "Assistant",
            settings_tab: "Settings",
            saved_on_device: "Saved on device",
            invite_copied_toast: "Invite link copied to clipboard",
        },
    }
}

impl std::fmt::Display for AppLocale {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.label())
    }
}

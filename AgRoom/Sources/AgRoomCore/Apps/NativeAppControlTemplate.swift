import Foundation

extension NativeAppTemplates {
    public static func controls() throws -> NativeAppDefinition {
        try NativeAppDefinition.decode(Data(controlsJSON.utf8))
    }

    private static let controlsJSON = #"""
    {
      "manifest": {
        "id": "native-controls",
        "version": 1,
        "dslVersion": 6,
        "nameKey": "name",
        "summaryKey": "summary",
        "icon": "slider.horizontal.3",
        "width": 1100,
        "height": 1000
      },
      "i18n": {
        "en": {
          "name": "Native Controls",
          "summary": "Explore native inputs, data editing and generated previews.",
          "parameters": "Parameters",
          "data": "Data",
          "results": "Results",
          "amount": "Amount",
          "opacity": "Opacity",
          "angle": "Angle",
          "date": "Date and time",
          "color": "Color",
          "font": "Font",
          "search": "Search rows",
          "mode": "Mode",
          "tags": "Tags",
          "choice": "Suggestion",
          "secret": "Private input",
          "secret-help": "This input is kept only for this window session.",
          "photo": "Photo",
          "paper": "Paper",
          "tile": "Tile",
          "center": "Center",
          "advanced": "Advanced",
          "advanced-help": "Selections and drafts belong to this app in this space.",
          "edit": "Edit note",
          "close": "Close",
          "info": "Information",
          "run": "Generate previews",
          "files": "Files",
          "folder": "Dialog folder",
          "image": "Generated image",
          "pdf": "Generated PDF",
          "web": "HTML preview",
          "media": "Media preview",
          "media-file": "Audio or video file",
          "name-label": "Name",
          "value-label": "Value",
          "parent-label": "Parent",
          "export": "Export image",
          "save": "Save image to app",
          "status": "Ready",
          "note": "Note",
          "open-popover": "Show popover",
          "open-alert": "Show alert"
        },
        "zh-Hans": {
          "name": "原生控件",
          "summary": "试用原生输入、数据编辑和生成结果预览。",
          "parameters": "参数",
          "data": "数据",
          "results": "结果",
          "amount": "金额",
          "opacity": "不透明度",
          "angle": "角度",
          "date": "日期与时间",
          "color": "颜色",
          "font": "字体",
          "search": "搜索数据",
          "mode": "模式",
          "tags": "标签",
          "choice": "输入建议",
          "secret": "私密输入",
          "secret-help": "此输入仅保留在当前窗口会话中。",
          "photo": "照片",
          "paper": "纸张",
          "tile": "平铺",
          "center": "居中",
          "advanced": "高级设置",
          "advanced-help": "选择和草稿归属于当前空间的本应用。",
          "edit": "编辑笔记",
          "close": "关闭",
          "info": "提示",
          "run": "生成预览",
          "files": "文件",
          "folder": "文件面板默认目录",
          "image": "生成图片",
          "pdf": "生成 PDF",
          "web": "HTML 预览",
          "media": "媒体预览",
          "media-file": "音频或视频文件",
          "name-label": "名称",
          "value-label": "数值",
          "parent-label": "父级",
          "export": "导出图片",
          "save": "将图片保存到应用",
          "status": "已就绪",
          "note": "笔记",
          "open-popover": "显示浮层",
          "open-alert": "显示提示"
        },
        "zh-Hant": {
          "name": "原生控制項",
          "summary": "試用原生輸入、資料編輯與產生結果預覽。",
          "parameters": "參數",
          "data": "資料",
          "results": "結果",
          "amount": "金額",
          "opacity": "不透明度",
          "angle": "角度",
          "date": "日期與時間",
          "color": "顏色",
          "font": "字體",
          "search": "搜尋資料",
          "mode": "模式",
          "tags": "標籤",
          "choice": "輸入建議",
          "secret": "私密輸入",
          "secret-help": "此輸入僅保留於目前視窗工作階段。",
          "photo": "照片",
          "paper": "紙張",
          "tile": "平鋪",
          "center": "置中",
          "advanced": "進階設定",
          "advanced-help": "選取與草稿歸屬目前空間的此應用。",
          "edit": "編輯筆記",
          "close": "關閉",
          "info": "提示",
          "run": "產生預覽",
          "files": "檔案",
          "folder": "檔案面板預設目錄",
          "image": "產生圖片",
          "pdf": "產生 PDF",
          "web": "HTML 預覽",
          "media": "媒體預覽",
          "media-file": "音訊或影片檔案",
          "name-label": "名稱",
          "value-label": "數值",
          "parent-label": "父層",
          "export": "匯出圖片",
          "save": "將圖片儲存至應用",
          "status": "已就緒",
          "note": "筆記",
          "open-popover": "顯示浮層",
          "open-alert": "顯示提示"
        },
        "es": {
          "name": "Controles nativos",
          "summary": "Prueba entradas nativas, edición de datos y vistas previas.",
          "parameters": "Parámetros",
          "data": "Datos",
          "results": "Resultados",
          "amount": "Importe",
          "opacity": "Opacidad",
          "angle": "Ángulo",
          "date": "Fecha y hora",
          "color": "Color",
          "font": "Fuente",
          "search": "Buscar filas",
          "mode": "Modo",
          "tags": "Etiquetas",
          "choice": "Sugerencia",
          "secret": "Entrada privada",
          "secret-help": "Esta entrada solo se conserva durante la sesión de esta ventana.",
          "photo": "Foto",
          "paper": "Papel",
          "tile": "Mosaico",
          "center": "Centro",
          "advanced": "Avanzado",
          "advanced-help": "Las selecciones y los borradores pertenecen a esta app y espacio.",
          "edit": "Editar nota",
          "close": "Cerrar",
          "info": "Información",
          "run": "Generar vistas previas",
          "files": "Archivos",
          "folder": "Carpeta inicial del diálogo",
          "image": "Imagen generada",
          "pdf": "PDF generado",
          "web": "Vista previa HTML",
          "media": "Vista previa multimedia",
          "media-file": "Archivo de audio o vídeo",
          "name-label": "Nombre",
          "value-label": "Valor",
          "parent-label": "Superior",
          "export": "Exportar imagen",
          "save": "Guardar imagen en la app",
          "status": "Listo",
          "note": "Nota",
          "open-popover": "Mostrar ventana emergente",
          "open-alert": "Mostrar aviso"
        },
        "fr": {
          "name": "Contrôles natifs",
          "summary": "Essayez les saisies natives, les tableaux et les aperçus générés.",
          "parameters": "Paramètres",
          "data": "Données",
          "results": "Résultats",
          "amount": "Montant",
          "opacity": "Opacité",
          "angle": "Angle",
          "date": "Date et heure",
          "color": "Couleur",
          "font": "Police",
          "search": "Rechercher des lignes",
          "mode": "Mode",
          "tags": "Étiquettes",
          "choice": "Suggestion",
          "secret": "Saisie privée",
          "secret-help": "Cette saisie est conservée pour la session de cette fenêtre.",
          "photo": "Photo",
          "paper": "Papier",
          "tile": "Mosaïque",
          "center": "Centre",
          "advanced": "Avancé",
          "advanced-help": "Les sélections et brouillons appartiennent à cette app et à cet espace.",
          "edit": "Modifier la note",
          "close": "Fermer",
          "info": "Information",
          "run": "Générer les aperçus",
          "files": "Fichiers",
          "folder": "Dossier initial du dialogue",
          "image": "Image générée",
          "pdf": "PDF généré",
          "web": "Aperçu HTML",
          "media": "Aperçu multimédia",
          "media-file": "Fichier audio ou vidéo",
          "name-label": "Nom",
          "value-label": "Valeur",
          "parent-label": "Parent",
          "export": "Exporter l’image",
          "save": "Enregistrer l’image dans l’app",
          "status": "Prêt",
          "note": "Note",
          "open-popover": "Afficher la fenêtre contextuelle",
          "open-alert": "Afficher une alerte"
        },
        "ar": {
          "name": "عناصر التحكم الأصلية",
          "summary": "جرّب الإدخال الأصلي وتحرير البيانات ومعاينة النتائج.",
          "parameters": "المعلمات",
          "data": "البيانات",
          "results": "النتائج",
          "amount": "المبلغ",
          "opacity": "التعتيم",
          "angle": "الزاوية",
          "date": "التاريخ والوقت",
          "color": "اللون",
          "font": "الخط",
          "search": "البحث في الصفوف",
          "mode": "الوضع",
          "tags": "الوسوم",
          "choice": "اقتراح",
          "secret": "إدخال خاص",
          "secret-help": "يُحتفظ بهذا الإدخال خلال جلسة هذه النافذة فقط.",
          "photo": "صورة",
          "paper": "ورق",
          "tile": "تجانب",
          "center": "توسيط",
          "advanced": "إعدادات متقدمة",
          "advanced-help": "تنتمي التحديدات والمسودات إلى هذا التطبيق في هذه المساحة.",
          "edit": "تعديل الملاحظة",
          "close": "إغلاق",
          "info": "معلومات",
          "run": "إنشاء المعاينات",
          "files": "الملفات",
          "folder": "مجلد الحوار الافتراضي",
          "image": "الصورة الناتجة",
          "pdf": "ملف PDF الناتج",
          "web": "معاينة HTML",
          "media": "معاينة الوسائط",
          "media-file": "ملف صوت أو فيديو",
          "name-label": "الاسم",
          "value-label": "القيمة",
          "parent-label": "الأصل",
          "export": "تصدير الصورة",
          "save": "حفظ الصورة في التطبيق",
          "status": "جاهز",
          "note": "ملاحظة",
          "open-popover": "عرض نافذة منبثقة",
          "open-alert": "عرض تنبيه"
        },
        "ru": {
          "name": "Нативные элементы",
          "summary": "Попробуйте ввод, редактирование данных и предпросмотр.",
          "parameters": "Параметры",
          "data": "Данные",
          "results": "Результаты",
          "amount": "Сумма",
          "opacity": "Непрозрачность",
          "angle": "Угол",
          "date": "Дата и время",
          "color": "Цвет",
          "font": "Шрифт",
          "search": "Поиск строк",
          "mode": "Режим",
          "tags": "Метки",
          "choice": "Подсказка",
          "secret": "Приватный ввод",
          "secret-help": "Этот ввод хранится только в течение сеанса окна.",
          "photo": "Фото",
          "paper": "Бумага",
          "tile": "Плитка",
          "center": "По центру",
          "advanced": "Дополнительно",
          "advanced-help": "Выбор и черновики принадлежат этому приложению и пространству.",
          "edit": "Изменить заметку",
          "close": "Закрыть",
          "info": "Информация",
          "run": "Создать предпросмотр",
          "files": "Файлы",
          "folder": "Начальная папка диалога",
          "image": "Созданное изображение",
          "pdf": "Созданный PDF",
          "web": "Просмотр HTML",
          "media": "Просмотр медиа",
          "media-file": "Аудио- или видеофайл",
          "name-label": "Название",
          "value-label": "Значение",
          "parent-label": "Родитель",
          "export": "Экспорт изображения",
          "save": "Сохранить изображение в приложении",
          "status": "Готово",
          "note": "Заметка",
          "open-popover": "Показать всплывающее окно",
          "open-alert": "Показать уведомление"
        }
      },
      "state": {
        "page": {
          "initial": "parameters-tab",
          "persistent": true
        },
        "amount": {
          "initial": 20,
          "persistent": true
        },
        "opacity": {
          "initial": 35,
          "persistent": true
        },
        "angle": {
          "initial": -30,
          "persistent": true
        },
        "date": {
          "initial": 1735689600,
          "persistent": true
        },
        "color": {
          "initial": "#345EAAFF",
          "persistent": true
        },
        "font": {
          "initial": "",
          "persistent": true
        },
        "fontfile": {
          "initial": "",
          "persistent": true
        },
        "search": {
          "initial": "",
          "persistent": false
        },
        "mode": {
          "initial": "tile",
          "persistent": true
        },
        "tags": {
          "initial": [
            "photo"
          ],
          "persistent": true
        },
        "choice": {
          "initial": "",
          "persistent": true
        },
        "secret": {
          "initial": "",
          "persistent": false
        },
        "files": {
          "initial": [],
          "persistent": true
        },
        "folder": {
          "initial": "",
          "persistent": false
        },
        "expanded": {
          "initial": true,
          "persistent": false
        },
        "dialog": {
          "initial": false,
          "persistent": false
        },
        "popover": {
          "initial": false,
          "persistent": false
        },
        "alert": {
          "initial": false,
          "persistent": false
        },
        "selected": {
          "initial": [],
          "persistent": false
        },
        "items": {
          "initial": [
            {
              "id": "first",
              "title": "A",
              "name": "A",
              "value": 20,
              "parent": ""
            },
            {
              "id": "second",
              "title": "B",
              "name": "B",
              "value": 70,
              "parent": "first"
            }
          ],
          "persistent": true
        },
        "ready": {
          "initial": false,
          "persistent": false
        },
        "html": {
          "initial": "",
          "persistent": false
        },
        "media-file": {
          "initial": "",
          "persistent": true
        },
        "note": {
          "initial": "",
          "persistent": true
        }
      },
      "dataSources": {
        "rows": {
          "kind": "state",
          "stateKey": "items",
          "searchKey": "search",
          "pageSize": 50,
          "columns": {
            "name": "string",
            "value": "number",
            "parent": "string"
          }
        }
      },
      "views": {
        "id": "root",
        "type": "vstack",
        "children": [
          {
            "id": "commands",
            "type": "toolbar",
            "children": [
              {
                "id": "edit-command",
                "type": "button",
                "textKey": "edit",
                "action": "show-dialog",
                "configuration": {
                  "icon": "square.and.pencil",
                  "shortcut": "e",
                  "modifiers": [
                    "command",
                    "shift"
                  ]
                }
              },
              {
                "id": "export-command",
                "type": "menu",
                "textKey": "export",
                "children": [
                  {
                    "id": "export-image",
                    "type": "button",
                    "textKey": "export",
                    "action": "export-image",
                    "enabledWhen": {
                      "binding": {
                        "state": "ready"
                      },
                      "operation": "isTrue"
                    }
                  }
                ]
              }
            ]
          },
          {
            "id": "pages",
            "type": "tabs",
            "stateKey": "page",
            "configuration": {
              "height": 780
            },
            "children": [
              {
                "id": "parameters-tab",
                "type": "groupBox",
                "textKey": "parameters",
                "children": [
                  {
                    "id": "parameters-form",
                    "type": "form",
                    "configuration": {
                      "height": 700
                    },
                    "children": [
                      {
                        "id": "amount",
                        "type": "numberField",
                        "textKey": "amount",
                        "stateKey": "amount",
                        "configuration": {
                          "minimum": 0,
                          "maximum": 100000,
                          "precision": 2
                        }
                      },
                      {
                        "id": "opacity",
                        "type": "slider",
                        "textKey": "opacity",
                        "stateKey": "opacity",
                        "configuration": {
                          "minimum": 0,
                          "maximum": 100,
                          "step": 1,
                          "precision": 0
                        }
                      },
                      {
                        "id": "angle",
                        "type": "stepper",
                        "textKey": "angle",
                        "stateKey": "angle",
                        "configuration": {
                          "minimum": -180,
                          "maximum": 180,
                          "step": 1,
                          "precision": 0
                        }
                      },
                      {
                        "id": "date",
                        "type": "datePicker",
                        "textKey": "date",
                        "stateKey": "date",
                        "configuration": {
                          "dateComponents": "dateAndTime",
                          "timeZone": "UTC"
                        }
                      },
                      {
                        "id": "color",
                        "type": "colorPicker",
                        "textKey": "color",
                        "stateKey": "color"
                      },
                      {
                        "id": "font",
                        "type": "fontPicker",
                        "textKey": "font",
                        "stateKey": "font",
                        "configuration": {
                          "fileStateKey": "fontfile"
                        }
                      },
                      {
                        "id": "mode-menu",
                        "type": "picker",
                        "textKey": "mode",
                        "stateKey": "mode",
                        "options": [
                          "tile",
                          "center"
                        ],
                        "configuration": {
                          "pickerStyle": "menu"
                        }
                      },
                      {
                        "id": "mode-segments",
                        "type": "picker",
                        "textKey": "mode",
                        "stateKey": "mode",
                        "options": [
                          "tile",
                          "center"
                        ],
                        "configuration": {
                          "pickerStyle": "segmented"
                        }
                      },
                      {
                        "id": "mode-radio",
                        "type": "picker",
                        "textKey": "mode",
                        "stateKey": "mode",
                        "options": [
                          "tile",
                          "center"
                        ],
                        "configuration": {
                          "pickerStyle": "radio"
                        }
                      },
                      {
                        "id": "choice",
                        "type": "comboBox",
                        "textKey": "choice",
                        "stateKey": "choice",
                        "options": [
                          "photo",
                          "paper"
                        ]
                      },
                      {
                        "id": "tags",
                        "type": "multiPicker",
                        "textKey": "tags",
                        "stateKey": "tags",
                        "options": [
                          "photo",
                          "paper"
                        ]
                      },
                      {
                        "id": "search",
                        "type": "searchField",
                        "textKey": "search",
                        "stateKey": "search"
                      },
                      {
                        "id": "secret",
                        "type": "secureField",
                        "textKey": "secret",
                        "stateKey": "secret",
                        "configuration": {
                          "helpKey": "secret-help"
                        }
                      },
                      {
                        "id": "advanced",
                        "type": "disclosureGroup",
                        "textKey": "advanced",
                        "stateKey": "expanded",
                        "children": [
                          {
                            "id": "advanced-note",
                            "type": "text",
                            "textKey": "advanced-help"
                          }
                        ]
                      }
                    ]
                  }
                ]
              },
              {
                "id": "data-tab",
                "type": "groupBox",
                "textKey": "data",
                "children": [
                  {
                    "id": "rows-split",
                    "type": "splitView",
                    "configuration": {
                      "height": 340
                    },
                    "children": [
                      {
                        "id": "rows-table",
                        "type": "table",
                        "source": "rows",
                        "configuration": {
                          "columns": [
                            {
                              "key": "name",
                              "labelKey": "name-label",
                              "editable": true
                            },
                            {
                              "key": "value",
                              "labelKey": "value-label",
                              "editable": true,
                              "format": "number"
                            },
                            {
                              "key": "parent",
                              "labelKey": "parent-label"
                            }
                          ],
                          "selectionKey": "selected",
                          "height": 320
                        }
                      },
                      {
                        "id": "rows-tree",
                        "type": "outline",
                        "source": "rows",
                        "configuration": {
                          "parentKey": "parent",
                          "selectionKey": "selected",
                          "height": 320
                        }
                      }
                    ]
                  },
                  {
                    "id": "rows-chart",
                    "type": "chart",
                    "textKey": "data",
                    "source": "rows",
                    "configuration": {
                      "xKey": "name",
                      "yKey": "value",
                      "chartStyle": "bar",
                      "columns": [
                        {
                          "key": "name",
                          "labelKey": "name-label"
                        },
                        {
                          "key": "value",
                          "labelKey": "value-label"
                        }
                      ],
                      "height": 180
                    }
                  },
                  {
                    "id": "rows-grid",
                    "type": "grid",
                    "source": "rows",
                    "configuration": {
                      "gridColumns": 2,
                      "selectionKey": "selected"
                    },
                    "children": [
                      {
                        "id": "row-name",
                        "type": "text",
                        "binding": {
                          "row": "title"
                        },
                        "style": "headline"
                      }
                    ]
                  },
                  {
                    "id": "rows-list",
                    "type": "list",
                    "source": "rows",
                    "configuration": {
                      "selectionKey": "selected",
                      "height": 140
                    }
                  }
                ]
              },
              {
                "id": "results-tab",
                "type": "groupBox",
                "textKey": "results",
                "children": [
                  {
                    "id": "result-inputs",
                    "type": "hstack",
                    "children": [
                      {
                        "id": "files",
                        "type": "filesPicker",
                        "textKey": "files",
                        "stateKey": "files",
                        "configuration": {
                          "contentTypes": [
                            "public.image",
                            "com.adobe.pdf"
                          ],
                          "directoryKey": "folder"
                        }
                      },
                      {
                        "id": "folder",
                        "type": "folderPicker",
                        "textKey": "folder",
                        "stateKey": "folder"
                      }
                    ]
                  },
                  {
                    "id": "generate",
                    "type": "button",
                    "textKey": "run",
                    "action": "generate",
                    "configuration": {
                      "buttonStyle": "prominent"
                    }
                  },
                  {
                    "id": "result-ready",
                    "type": "label",
                    "textKey": "status",
                    "configuration": {
                      "icon": "checkmark.circle"
                    },
                    "visibleWhen": {
                      "binding": {
                        "state": "ready"
                      },
                      "operation": "isTrue"
                    }
                  },
                  {
                    "id": "result-progress",
                    "type": "progress",
                    "textKey": "run",
                    "binding": {
                      "runtime": "progress"
                    },
                    "visibleWhen": {
                      "binding": {
                        "runtime": "busy"
                      },
                      "operation": "isTrue"
                    }
                  },
                  {
                    "id": "result-gauge",
                    "type": "gauge",
                    "textKey": "opacity",
                    "binding": {
                      "state": "opacity"
                    },
                    "configuration": {
                      "total": 100
                    }
                  },
                  {
                    "id": "previews",
                    "type": "splitView",
                    "configuration": {
                      "height": 260
                    },
                    "children": [
                      {
                        "id": "preview-image",
                        "type": "image",
                        "binding": {
                          "literal": "artifact:preview.png"
                        },
                        "configuration": {
                          "height": 240
                        }
                      },
                      {
                        "id": "preview-pdf",
                        "type": "pdf",
                        "binding": {
                          "literal": "artifact:report.pdf"
                        },
                        "configuration": {
                          "height": 240
                        }
                      }
                    ]
                  },
                  {
                    "id": "preview-html",
                    "type": "webPreview",
                    "binding": {
                      "state": "html"
                    },
                    "configuration": {
                      "format": "html",
                      "height": 100
                    }
                  },
                  {
                    "id": "media-file",
                    "type": "filePicker",
                    "textKey": "media-file",
                    "stateKey": "media-file",
                    "configuration": {
                      "contentTypes": [
                        "public.movie",
                        "public.audio"
                      ],
                      "allowsImport": true
                    }
                  },
                  {
                    "id": "preview-media",
                    "type": "media",
                    "binding": {
                      "state": "media-file"
                    },
                    "configuration": {
                      "height": 160
                    }
                  },
                  {
                    "id": "save-preview",
                    "type": "button",
                    "textKey": "save",
                    "action": "save-image",
                    "enabledWhen": {
                      "binding": {
                        "state": "ready"
                      },
                      "operation": "isTrue"
                    }
                  }
                ]
              }
            ]
          },
          {
            "id": "edit-sheet",
            "type": "sheet",
            "textKey": "edit",
            "stateKey": "dialog",
            "configuration": {
              "height": 320
            },
            "children": [
              {
                "id": "note-input",
                "type": "textEditor",
                "textKey": "note",
                "stateKey": "note"
              },
              {
                "id": "close-sheet",
                "type": "button",
                "textKey": "close",
                "action": "close-dialog"
              }
            ]
          },
          {
            "id": "open-popover",
            "type": "button",
            "textKey": "open-popover",
            "action": "show-popover"
          },
          {
            "id": "info-popover",
            "type": "popover",
            "textKey": "info",
            "stateKey": "popover",
            "configuration": {
              "height": 160
            },
            "children": [
              {
                "id": "popover-text",
                "type": "text",
                "textKey": "advanced-help"
              }
            ]
          },
          {
            "id": "open-alert",
            "type": "button",
            "textKey": "open-alert",
            "action": "show-alert"
          },
          {
            "id": "info-alert",
            "type": "alert",
            "textKey": "info",
            "stateKey": "alert",
            "configuration": {
              "messageKey": "advanced-help"
            },
            "children": [
              {
                "id": "alert-close",
                "type": "button",
                "textKey": "close",
                "action": "close-alert",
                "configuration": {
                  "role": "cancel"
                }
              }
            ]
          }
        ]
      },
      "actions": {
        "generate": {
          "type": "runPython",
          "script": "preview",
          "inputs": {
            "rows": {
              "state": "items"
            }
          },
          "resultBindings": {
            "ready": "ready",
            "html": "html"
          },
          "fileInputs": {
            "attachments": {
              "state": "files"
            }
          }
        },
        "export-image": {
          "type": "exportFile",
          "value": {
            "literal": "artifact:preview.png"
          },
          "stateKey": "folder"
        },
        "save-image": {
          "type": "saveArtifact",
          "value": {
            "literal": "artifact:preview.png"
          }
        },
        "show-dialog": {
          "type": "setState",
          "stateKey": "dialog",
          "value": {
            "literal": true
          }
        },
        "close-dialog": {
          "type": "setState",
          "stateKey": "dialog",
          "value": {
            "literal": false
          }
        },
        "show-popover": {
          "type": "setState",
          "stateKey": "popover",
          "value": {
            "literal": true
          }
        },
        "show-alert": {
          "type": "setState",
          "stateKey": "alert",
          "value": {
            "literal": true
          }
        },
        "close-alert": {
          "type": "setState",
          "stateKey": "alert",
          "value": {
            "literal": false
          }
        }
      },
      "scripts": {
        "preview": {
          "source": "import html\nimport json\nimport struct\nimport zlib\nfrom pathlib import Path\n\ndef main(inputs, context):\n    output = Path(context['outputDirectory'])\n    width, height = 320, 160\n    pixels = b''.join(b'\\x00' + bytes([40, 110, 170]) * width for _ in range(height))\n    def chunk(kind, content):\n        return struct.pack('>I', len(content)) + kind + content + struct.pack('>I', zlib.crc32(kind + content) & 0xffffffff)\n    image = b'\\x89PNG\\r\\n\\x1a\\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', width, height, 8, 2, 0, 0, 0))\n    image += chunk(b'IDAT', zlib.compress(pixels)) + chunk(b'IEND', b'')\n    (output / 'preview.png').write_bytes(image)\n    text = json.dumps(inputs['rows'], ensure_ascii=False)\n    text += '\\n' + '\\n'.join(item['name'] for item in context['fileGroups']['attachments'])\n    objects = [\n        b'<< /Type /Catalog /Pages 2 0 R >>',\n        b'<< /Type /Pages /Kids [3 0 R] /Count 1 >>',\n        b'<< /Type /Page /Parent 2 0 R /MediaBox [0 0 320 160] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',\n        b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',\n    ]\n    content = b'BT /F1 20 Tf 24 80 Td (AgRoom) Tj ET'\n    objects.append(b'<< /Length ' + str(len(content)).encode() + b' >>\\nstream\\n' + content + b'\\nendstream')\n    pdf = b'%PDF-1.4\\n'\n    offsets = [0]\n    for index, body in enumerate(objects, 1):\n        offsets.append(len(pdf))\n        pdf += str(index).encode() + b' 0 obj\\n' + body + b'\\nendobj\\n'\n    xref = len(pdf)\n    pdf += b'xref\\n0 6\\n0000000000 65535 f \\n' + b''.join(('%010d 00000 n \\n' % offset).encode() for offset in offsets[1:])\n    pdf += ('trailer\\n<< /Size 6 /Root 1 0 R >>\\nstartxref\\n%d\\n%%%%EOF' % xref).encode()\n    (output / 'report.pdf').write_bytes(pdf)\n    return {'ready': True, 'html': '<pre>' + html.escape(text) + '</pre>'}\n",
          "inputTypes": {
            "rows": "array"
          },
          "outputTypes": {
            "ready": "bool",
            "html": "string"
          },
          "requirements": []
        }
      }
    }
    """#
}

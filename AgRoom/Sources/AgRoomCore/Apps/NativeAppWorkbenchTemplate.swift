import Foundation

extension NativeAppTemplates {
    public static func workbench() throws -> NativeAppDefinition {
        try NativeAppDefinition.decode(Data(workbenchJSON.utf8))
    }
    private static let workbenchJSON = #"""
    {
      "manifest": {
        "id": "native-workbench",
        "version": 1,
        "dslVersion": 7,
        "nameKey": "name",
        "summaryKey": "summary",
        "icon": "rectangle.3.group",
        "width": 1200,
        "height": 980
      },
      "i18n": {
        "en": {
          "name": "Native Workbench",
          "summary": "Editors, structured state, canvas and transactional workflows.",
          "documents": "Documents",
          "data": "Data",
          "drawing": "Drawing",
          "settings": "Settings",
          "rich": "Rich text",
          "code": "Code",
          "markdown": "Markdown",
          "tags": "Tags",
          "font": "Font",
          "period": "Period",
          "range": "Range",
          "rating": "Rating",
          "title": "Name",
          "score": "Score",
          "active": "Active",
          "edit": "Edit details",
          "step-one": "Step one",
          "step-two": "Step two",
          "result": "Result",
          "open-inspector": "Open inspector",
          "inspector": "Inspector",
          "image": "Image",
          "draw-text": "Drawing text",
          "tool": "Tool",
          "undo": "Undo",
          "redo": "Redo",
          "navigate": "Navigate",
          "destination": "Destination",
          "back": "Back",
          "home": "Home",
          "folder": "Choose folder",
          "files": "Selected files",
          "import": "Import folder",
          "path": "Path",
          "ready": "Ready"
        },
        "zh-Hans": {
          "name": "原生工作台",
          "summary": "编辑器、结构化状态、画布与事务式流程。",
          "documents": "文档",
          "data": "数据",
          "drawing": "绘图",
          "settings": "设置",
          "rich": "富文本",
          "code": "代码",
          "markdown": "Markdown",
          "tags": "标签",
          "font": "字体",
          "period": "日期区间",
          "range": "范围",
          "rating": "评分",
          "title": "名称",
          "score": "分数",
          "active": "启用",
          "edit": "编辑详情",
          "step-one": "第一步",
          "step-two": "第二步",
          "result": "返回结果",
          "open-inspector": "打开检查器",
          "inspector": "检查器",
          "image": "图片",
          "draw-text": "绘图文字",
          "tool": "工具",
          "undo": "撤销",
          "redo": "重做",
          "navigate": "进入页面",
          "destination": "目标页面",
          "back": "返回",
          "home": "首页",
          "folder": "选择目录",
          "files": "选定文件",
          "import": "导入目录",
          "path": "路径",
          "ready": "就绪"
        },
        "zh-Hant": {
          "name": "原生工作臺",
          "summary": "編輯器、結構化狀態、畫布與交易式流程。",
          "documents": "文件",
          "data": "資料",
          "drawing": "繪圖",
          "settings": "設定",
          "rich": "富文字",
          "code": "程式碼",
          "markdown": "Markdown",
          "tags": "標籤",
          "font": "字型",
          "period": "日期區間",
          "range": "範圍",
          "rating": "評分",
          "title": "名稱",
          "score": "分數",
          "active": "啟用",
          "edit": "編輯詳細資訊",
          "step-one": "第一步",
          "step-two": "第二步",
          "result": "傳回結果",
          "open-inspector": "開啟檢查器",
          "inspector": "檢查器",
          "image": "圖片",
          "draw-text": "繪圖文字",
          "tool": "工具",
          "undo": "復原",
          "redo": "重做",
          "navigate": "進入頁面",
          "destination": "目標頁面",
          "back": "返回",
          "home": "首頁",
          "folder": "選擇目錄",
          "files": "選定檔案",
          "import": "匯入目錄",
          "path": "路徑",
          "ready": "就緒"
        },
        "es": {
          "name": "Taller nativo",
          "summary": "Editores, datos estructurados, lienzo y transacciones.",
          "documents": "Documentos",
          "data": "Datos",
          "drawing": "Dibujo",
          "settings": "Ajustes",
          "rich": "Texto enriquecido",
          "code": "Código",
          "markdown": "Markdown",
          "tags": "Etiquetas",
          "font": "Fuente",
          "period": "Período",
          "range": "Intervalo",
          "rating": "Valoración",
          "title": "Nombre",
          "score": "Puntuación",
          "active": "Activo",
          "edit": "Editar detalles",
          "step-one": "Primer paso",
          "step-two": "Segundo paso",
          "result": "Resultado",
          "open-inspector": "Abrir inspector",
          "inspector": "Inspector",
          "image": "Imagen",
          "draw-text": "Texto del dibujo",
          "tool": "Herramienta",
          "undo": "Deshacer",
          "redo": "Rehacer",
          "navigate": "Ir a la página",
          "destination": "Destino",
          "back": "Volver",
          "home": "Inicio",
          "folder": "Elegir carpeta",
          "files": "Archivos elegidos",
          "import": "Importar carpeta",
          "path": "Ruta",
          "ready": "Listo"
        },
        "fr": {
          "name": "Atelier natif",
          "summary": "Éditeurs, données structurées, canevas et transactions.",
          "documents": "Documents",
          "data": "Données",
          "drawing": "Dessin",
          "settings": "Réglages",
          "rich": "Texte enrichi",
          "code": "Code",
          "markdown": "Markdown",
          "tags": "Étiquettes",
          "font": "Police",
          "period": "Période",
          "range": "Intervalle",
          "rating": "Note",
          "title": "Nom",
          "score": "Score",
          "active": "Actif",
          "edit": "Modifier les détails",
          "step-one": "Première étape",
          "step-two": "Deuxième étape",
          "result": "Résultat",
          "open-inspector": "Ouvrir l’inspecteur",
          "inspector": "Inspecteur",
          "image": "Image",
          "draw-text": "Texte du dessin",
          "tool": "Outil",
          "undo": "Annuler",
          "redo": "Rétablir",
          "navigate": "Ouvrir la page",
          "destination": "Destination",
          "back": "Retour",
          "home": "Accueil",
          "folder": "Choisir un dossier",
          "files": "Fichiers choisis",
          "import": "Importer le dossier",
          "path": "Chemin",
          "ready": "Prêt"
        },
        "ar": {
          "name": "ورشة أصلية",
          "summary": "محررات وبيانات منظمة ولوحة رسم ومعاملات.",
          "documents": "المستندات",
          "data": "البيانات",
          "drawing": "الرسم",
          "settings": "الإعدادات",
          "rich": "نص منسق",
          "code": "شفرة",
          "markdown": "Markdown",
          "tags": "الوسوم",
          "font": "الخط",
          "period": "الفترة",
          "range": "النطاق",
          "rating": "التقييم",
          "title": "الاسم",
          "score": "النتيجة",
          "active": "نشط",
          "edit": "تحرير التفاصيل",
          "step-one": "الخطوة الأولى",
          "step-two": "الخطوة الثانية",
          "result": "النتيجة",
          "open-inspector": "فتح المفتش",
          "inspector": "المفتش",
          "image": "صورة",
          "draw-text": "نص الرسم",
          "tool": "الأداة",
          "undo": "تراجع",
          "redo": "إعادة",
          "navigate": "فتح الصفحة",
          "destination": "الوجهة",
          "back": "رجوع",
          "home": "الرئيسية",
          "folder": "اختيار مجلد",
          "files": "الملفات المحددة",
          "import": "استيراد المجلد",
          "path": "المسار",
          "ready": "جاهز"
        },
        "ru": {
          "name": "Нативная мастерская",
          "summary": "Редакторы, структурированные данные, холст и транзакции.",
          "documents": "Документы",
          "data": "Данные",
          "drawing": "Рисование",
          "settings": "Настройки",
          "rich": "Форматированный текст",
          "code": "Код",
          "markdown": "Markdown",
          "tags": "Метки",
          "font": "Шрифт",
          "period": "Период",
          "range": "Диапазон",
          "rating": "Оценка",
          "title": "Имя",
          "score": "Баллы",
          "active": "Активно",
          "edit": "Изменить сведения",
          "step-one": "Первый шаг",
          "step-two": "Второй шаг",
          "result": "Результат",
          "open-inspector": "Открыть инспектор",
          "inspector": "Инспектор",
          "image": "Изображение",
          "draw-text": "Текст рисунка",
          "tool": "Инструмент",
          "undo": "Отменить",
          "redo": "Повторить",
          "navigate": "Открыть страницу",
          "destination": "Назначение",
          "back": "Назад",
          "home": "Главная",
          "folder": "Выбрать папку",
          "files": "Выбранные файлы",
          "import": "Импорт папки",
          "path": "Путь",
          "ready": "Готово"
        }
      },
      "state": {
        "page": {
          "initial": "documents-page",
          "persistent": true
        },
        "rich": {
          "initial": {
            "text": "Hello",
            "runs": []
          },
          "persistent": true
        },
        "code": {
          "initial": "{\"ready\": true}",
          "persistent": true
        },
        "markdown": {
          "initial": "# Hello\n\nEdit this document.",
          "persistent": true
        },
        "tags": {
          "initial": [
            "draft"
          ],
          "persistent": true
        },
        "font": {
          "initial": {
            "name": "",
            "size": 16,
            "color": "#2458AAFF"
          },
          "persistent": true
        },
        "period": {
          "initial": {
            "start": 1795996800,
            "end": 1796601600
          },
          "persistent": true
        },
        "range": {
          "initial": {
            "lower": 20,
            "upper": 80
          },
          "persistent": true
        },
        "rating": {
          "initial": 3,
          "persistent": true
        },
        "workspace": {
          "initial": {
            "title": "Draft",
            "rows": [
              {
                "id": "first",
                "title": "Example",
                "score": 42,
                "active": true
              }
            ]
          },
          "persistent": true
        },
        "selected": {
          "initial": [],
          "persistent": true
        },
        "visible-columns": {
          "initial": [
            "title",
            "score",
            "active"
          ],
          "persistent": true
        },
        "sort": {
          "initial": [],
          "persistent": true
        },
        "scene": {
          "initial": {
            "width": 800,
            "height": 500,
            "background": "#FFFFFFFF",
            "items": [
              {
                "id": "welcome",
                "type": "rectangle",
                "x": 60,
                "y": 60,
                "width": 240,
                "height": 140,
                "fill": "#B7D5FFFF",
                "stroke": "#2458AAFF",
                "cornerRadius": 12
              }
            ]
          },
          "persistent": true
        },
        "tool": {
          "initial": "select",
          "persistent": true
        },
        "drawing-text": {
          "initial": "Hello",
          "persistent": true
        },
        "image": {
          "initial": "",
          "persistent": true
        },
        "directory": {
          "initial": "",
          "persistent": false
        },
        "files": {
          "initial": [],
          "persistent": true
        },
        "dialog-open": {
          "initial": false,
          "persistent": false
        },
        "dialog-step": {
          "initial": 0,
          "persistent": false
        },
        "dialog-result": {
          "initial": {},
          "persistent": true
        },
        "inspector-open": {
          "initial": false,
          "persistent": false
        },
        "window-frame": {
          "initial": {
            "x": 200,
            "y": 200,
            "width": 500,
            "height": 400
          },
          "persistent": true
        },
        "routes": {
          "initial": [],
          "persistent": true
        },
        "split-visibility": {
          "initial": "all",
          "persistent": true
        },
        "row-id": {
          "initial": "",
          "persistent": true
        }
      },
      "dataSources": {
        "rows": {
          "kind": "state",
          "stateKey": "workspace",
          "statePath": [
            "rows"
          ],
          "columns": {
            "score": "number",
            "active": "bool"
          },
          "pageSize": 20
        }
      },
      "actions": {
        "undo": {
          "type": "undo"
        },
        "redo": {
          "type": "redo"
        },
        "edit": {
          "type": "beginDialog",
          "advanced": {
            "nodeID": "wizard"
          }
        },
        "inspect": {
          "type": "setState",
          "stateKey": "inspector-open",
          "value": {
            "literal": true
          }
        },
        "import": {
          "type": "importDirectory",
          "advanced": {
            "nodeID": "input-files"
          }
        },
        "navigate": {
          "type": "updateState",
          "advanced": {
            "mutations": [
              {
                "operation": "append",
                "stateKey": "routes",
                "value": {
                  "literal": "route-detail"
                }
              }
            ]
          }
        },
        "back": {
          "type": "setState",
          "stateKey": "routes",
          "value": {
            "literal": []
          }
        },
        "uppercase": {
          "type": "updateState",
          "advanced": {
            "mutations": [
              {
                "operation": "set",
                "stateKey": "workspace",
                "path": [
                  "title"
                ],
                "value": {
                  "expression": {
                    "operation": "uppercase",
                    "arguments": [
                      {
                        "state": "workspace",
                        "path": [
                          "title"
                        ]
                      }
                    ]
                  }
                }
              }
            ]
          }
        }
      },
      "views": {
        "id": "root",
        "type": "vstack",
        "children": [
          {
            "id": "commands",
            "type": "hstack",
            "children": [
              {
                "id": "undo-button",
                "type": "button",
                "textKey": "undo",
                "action": "undo"
              },
              {
                "id": "redo-button",
                "type": "button",
                "textKey": "redo",
                "action": "redo"
              },
              {
                "id": "inspect-button",
                "type": "button",
                "textKey": "open-inspector",
                "action": "inspect"
              },
              {
                "id": "status-badge",
                "type": "badge",
                "textKey": "ready"
              }
            ]
          },
          {
            "id": "main-navigation",
            "type": "navigationSplitView",
            "stateKey": "page",
            "children": [
              {
                "id": "documents-page",
                "type": "vstack",
                "textKey": "documents",
                "children": [
                  {
                    "id": "rich-input",
                    "type": "richTextEditor",
                    "textKey": "rich",
                    "stateKey": "rich",
                    "configuration": {
                      "height": 240,
                      "advanced": {
                        "editor": {
                          "placeholderKey": "rich"
                        }
                      }
                    }
                  },
                  {
                    "id": "code-input",
                    "type": "codeEditor",
                    "textKey": "code",
                    "stateKey": "code",
                    "configuration": {
                      "height": 200,
                      "advanced": {
                        "editor": {
                          "language": "json",
                          "showsLineNumbers": true,
                          "tabWidth": 2
                        }
                      }
                    }
                  },
                  {
                    "id": "markdown-input",
                    "type": "markdownEditor",
                    "textKey": "markdown",
                    "stateKey": "markdown",
                    "configuration": {
                      "height": 240,
                      "advanced": {
                        "editor": {
                          "showsPreview": true
                        }
                      }
                    }
                  },
                  {
                    "id": "markdown-view",
                    "type": "markdown",
                    "binding": {
                      "state": "markdown"
                    },
                    "configuration": {
                      "height": 200
                    }
                  },
                  {
                    "id": "tokens",
                    "type": "tokenField",
                    "textKey": "tags",
                    "stateKey": "tags",
                    "options": [
                      "ready",
                      "home"
                    ]
                  }
                ]
              },
              {
                "id": "data-page",
                "type": "vstack",
                "textKey": "data",
                "children": [
                  {
                    "id": "nested-title",
                    "type": "textField",
                    "textKey": "title",
                    "stateKey": "workspace",
                    "statePath": [
                      "title"
                    ]
                  },
                  {
                    "id": "uppercase-button",
                    "type": "button",
                    "textKey": "title",
                    "action": "uppercase"
                  },
                  {
                    "id": "editable-table",
                    "type": "table",
                    "source": "rows",
                    "configuration": {
                      "height": 240,
                      "selectionKey": "selected",
                      "columns": [
                        {
                          "key": "title",
                          "labelKey": "title",
                          "editable": true
                        },
                        {
                          "key": "score",
                          "labelKey": "score",
                          "editable": true
                        },
                        {
                          "key": "active",
                          "labelKey": "active",
                          "editable": true
                        }
                      ],
                      "advanced": {
                        "collection": {
                          "insertable": true,
                          "deletable": true,
                          "reorderable": true,
                          "visibilityKey": "visible-columns",
                          "sortKey": "sort"
                        }
                      }
                    }
                  },
                  {
                    "id": "open-wizard",
                    "type": "button",
                    "textKey": "edit",
                    "action": "edit"
                  },
                  {
                    "id": "result-view",
                    "type": "text",
                    "binding": {
                      "state": "dialog-result"
                    }
                  },
                  {
                    "id": "master-detail",
                    "type": "navigationSplitView",
                    "stateKey": "row-id",
                    "source": "rows",
                    "children": [
                      {
                        "id": "row-detail",
                        "type": "text",
                        "binding": {
                          "typedRow": {
                            "source": "rows",
                            "field": "title"
                          }
                        }
                      }
                    ],
                    "configuration": {
                      "height": 200,
                      "advanced": {
                        "navigation": {
                          "style": "data"
                        }
                      }
                    }
                  }
                ]
              },
              {
                "id": "drawing-page",
                "type": "vstack",
                "textKey": "drawing",
                "children": [
                  {
                    "id": "drawing-text-input",
                    "type": "textField",
                    "textKey": "draw-text",
                    "stateKey": "drawing-text"
                  },
                  {
                    "id": "canvas-image",
                    "type": "imagePicker",
                    "textKey": "image",
                    "stateKey": "image"
                  },
                  {
                    "id": "canvas-input",
                    "type": "canvas",
                    "textKey": "drawing",
                    "stateKey": "scene",
                    "configuration": {
                      "height": 360,
                      "advanced": {
                        "canvas": {
                          "toolKey": "tool",
                          "imageKey": "image",
                          "textKey": "drawing-text"
                        }
                      }
                    }
                  }
                ]
              },
              {
                "id": "settings-page",
                "type": "vstack",
                "textKey": "settings",
                "children": [
                  {
                    "id": "font-input",
                    "type": "fontDescriptor",
                    "textKey": "font",
                    "stateKey": "font",
                    "configuration": {
                      "advanced": {
                        "font": {
                          "sampleKey": "ready",
                          "showsPreview": true,
                          "allowsVariations": true
                        }
                      }
                    }
                  },
                  {
                    "id": "date-range",
                    "type": "dateRangePicker",
                    "textKey": "period",
                    "stateKey": "period",
                    "configuration": {
                      "dateComponents": "date",
                      "timeZone": "Asia/Shanghai",
                      "advanced": {
                        "date": {
                          "style": "graphical"
                        }
                      }
                    }
                  },
                  {
                    "id": "range-input",
                    "type": "rangeSlider",
                    "textKey": "range",
                    "stateKey": "range",
                    "configuration": {
                      "minimum": 0,
                      "maximum": 100
                    }
                  },
                  {
                    "id": "rating-input",
                    "type": "rating",
                    "textKey": "rating",
                    "stateKey": "rating"
                  },
                  {
                    "id": "directory-input",
                    "type": "folderPicker",
                    "textKey": "folder",
                    "stateKey": "directory"
                  },
                  {
                    "id": "input-files",
                    "type": "filesPicker",
                    "textKey": "files",
                    "stateKey": "files",
                    "configuration": {
                      "directoryKey": "directory",
                      "advanced": {
                        "file": {
                          "recursive": true,
                          "limit": 16
                        }
                      }
                    }
                  },
                  {
                    "id": "import-folder",
                    "type": "button",
                    "textKey": "import",
                    "action": "import"
                  },
                  {
                    "id": "path-input",
                    "type": "pathControl",
                    "textKey": "path",
                    "stateKey": "image",
                    "configuration": {
                      "advanced": {
                        "file": {
                          "mode": "file"
                        }
                      }
                    }
                  },
                  {
                    "id": "route-stack",
                    "type": "navigationStack",
                    "stateKey": "routes",
                    "children": [
                      {
                        "id": "route-home",
                        "type": "vstack",
                        "textKey": "home",
                        "children": [
                          {
                            "id": "go-route",
                            "type": "button",
                            "textKey": "navigate",
                            "action": "navigate"
                          }
                        ]
                      },
                      {
                        "id": "route-detail",
                        "type": "vstack",
                        "textKey": "destination",
                        "children": [
                          {
                            "id": "back-route",
                            "type": "button",
                            "textKey": "back",
                            "action": "back"
                          }
                        ]
                      }
                    ],
                    "configuration": {
                      "height": 140
                    }
                  }
                ]
              }
            ],
            "configuration": {
              "height": 650,
              "advanced": {
                "navigation": {
                  "style": "pages",
                  "visibilityKey": "split-visibility"
                }
              }
            }
          },
          {
            "id": "wizard",
            "type": "sheet",
            "textKey": "edit",
            "stateKey": "dialog-open",
            "children": [
              {
                "id": "wizard-first",
                "type": "vstack",
                "textKey": "step-one",
                "children": [
                  {
                    "id": "wizard-title",
                    "type": "textField",
                    "textKey": "title",
                    "stateKey": "workspace",
                    "statePath": [
                      "title"
                    ],
                    "configuration": {
                      "required": true
                    }
                  }
                ]
              },
              {
                "id": "wizard-second",
                "type": "vstack",
                "textKey": "step-two",
                "children": [
                  {
                    "id": "wizard-tags",
                    "type": "tokenField",
                    "textKey": "tags",
                    "stateKey": "tags"
                  }
                ]
              }
            ],
            "configuration": {
              "advanced": {
                "dialog": {
                  "keys": [
                    "workspace",
                    "tags"
                  ],
                  "stepKey": "dialog-step",
                  "resultKey": "dialog-result"
                }
              }
            }
          },
          {
            "id": "inspector-window",
            "type": "window",
            "textKey": "inspector",
            "stateKey": "inspector-open",
            "children": [
              {
                "id": "inspector-title",
                "type": "text",
                "binding": {
                  "state": "workspace",
                  "path": [
                    "title"
                  ]
                },
                "configuration": {
                  "advanced": {
                    "layout": {
                      "fontKey": "font"
                    }
                  }
                }
              },
              {
                "id": "inspector-range",
                "type": "text",
                "binding": {
                  "state": "range"
                }
              }
            ],
            "configuration": {
              "advanced": {
                "window": {
                  "width": 500,
                  "height": 400,
                  "inspector": true,
                  "frameKey": "window-frame"
                }
              }
            }
          }
        ]
      }
    }
    """#
}

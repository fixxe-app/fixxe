package com.example.currencyconverter.ui

data class CurrencyItem(
    val code: String,
    val name: String,
    val flag: String,
    val symbol: String,
    val amount: Double,
    val rateText: String,
    /** сумма и курс пересчитаны с поправкой — строка помечается */
    val adjusted: Boolean = false,
    /** Курс центробанка: валюты нет в его листе. cbNote — краткое имя банка:
     *  есть и unlisted=false — курс рыночный, строка помечается; unlisted — суммы нет */
    val cbNote: String? = null,
    val unlisted: Boolean = false
)

data class CurrencyInfo(val code: String, val name: String)

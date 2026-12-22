package com.github.chainoftrustlab.app

import org.springframework.beans.factory.annotation.Value
import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.RestController

data class Greeting(val message: String)

@RestController
class GreetingController(@Value($$"${spring.application.name}") private val app: String) {

    @GetMapping("/greeting")
    fun greeting() = Greeting("Hello from $app, provisioned without a pipeline")

}

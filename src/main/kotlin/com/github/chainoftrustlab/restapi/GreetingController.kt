package com.github.chainoftrustlab.restapi

import org.springframework.web.bind.annotation.GetMapping
import org.springframework.web.bind.annotation.RestController

data class Greeting(val message: String)

@RestController
class GreetingController {

    @GetMapping("/greeting")
    fun greeting() = Greeting("Hello from rest-api")

}

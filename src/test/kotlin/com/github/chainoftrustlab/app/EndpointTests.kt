package com.github.chainoftrustlab.app

import org.junit.jupiter.api.Test
import org.junit.jupiter.params.ParameterizedTest
import org.junit.jupiter.params.provider.ValueSource
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.beans.factory.annotation.Value
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc
import org.springframework.test.web.servlet.MockMvc
import org.springframework.test.web.servlet.get

@SpringBootTest
@AutoConfigureMockMvc
class EndpointTests(
    @Autowired private val mockMvc: MockMvc,
    @Value($$"${spring.application.name}") private val app: String,
) {

    @Test
    fun greeting() {
        mockMvc.get("/greeting").andExpect {
            status { isOk() }
            jsonPath("$.message") { value("Hello from $app, provisioned without a pipeline") }
        }
    }

    @Test
    fun healthIsExposed() {
        mockMvc.get("/actuator/health").andExpect {
            status { isOk() }
            jsonPath("$.status") { value("UP") }
        }
    }

    @ParameterizedTest
    @ValueSource(strings = ["/actuator", "/actuator/env", "/actuator/beans", "/actuator/info", "/actuator/metrics"])
    fun otherActuatorPathsAreNotExposed(path: String) {
        mockMvc.get(path).andExpect {
            status { isNotFound() }
        }
    }

}
